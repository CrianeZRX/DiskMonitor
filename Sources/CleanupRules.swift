import AppKit
import Darwin

// MARK: - 数据模型

enum CleanupRisk {
    case safe     // 缓存、临时文件：删除后会自动重建
    case review   // 需要用户确认：删除后不会自动回来
}

enum CleanupSource {
    case rule     // 内置规则
    case ai       // 本机 Claude Code / Codex 的建议
}

struct CleanupCandidate: Identifiable {
    let id: String
    let category: String
    let title: String
    let detail: String
    let paths: [String]
    var size: Int64
    let risk: CleanupRisk
    var source: CleanupSource = .rule
    /// 只能永久删除（例如清空废纸篓）
    var permanentOnly = false
}

enum CleanupCategory {
    static let order = ["应用缓存", "浏览器临时副本", "编辑器与扩展", "开发工具缓存",
                        "安装包与备份", "AI 工具残留", "日志", "废纸篓", "AI 建议"]
}

// MARK: - 文件系统小工具

enum FS {
    static let home = NSHomeDirectory()

    static func children(_ dir: String) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        let base = dir.hasSuffix("/") ? dir : dir + "/"
        return names.map { base + $0 }
    }

    static func stat(_ path: String) -> Darwin.stat? {
        var st = Darwin.stat()
        return lstat(path, &st) == 0 ? st : nil
    }

    static func exists(_ path: String) -> Bool { stat(path) != nil }

    static func isDir(_ path: String) -> Bool {
        guard let st = stat(path) else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    static func mtime(_ path: String) -> Date? {
        guard let st = stat(path) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
    }

    /// 目录自身及其第一层条目中最新的修改时间（目录的 mtime 只在增删条目时变化）
    static func newestMTime(_ dir: String) -> Date? {
        ([dir] + children(dir)).compactMap(mtime).max()
    }

    /// 实际占用的磁盘空间（目录递归统计；不跟随符号链接，不触发 iCloud 下载）
    static func size(_ path: String) -> Int64 {
        guard let st = stat(path) else { return 0 }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            let r = TreeScanner().scan(path: path, name: "", minKeep: .max, excludes: [],
                                       sameDevice: true, progress: nil)
            return r?.root.size ?? 0
        }
        return Int64(st.st_blocks) * 512
    }

    static func size(_ paths: [String]) -> Int64 { paths.reduce(0) { $0 + size($1) } }

    /// 把路径里的主目录替换成 ~，便于展示
    static func abbreviate(_ path: String) -> String {
        path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    static func expand(_ path: String) -> String {
        let p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = p == "~" ? home : p.hasPrefix("~/") ? home + p.dropFirst(1) : p
        var s = (expanded as NSString).standardizingPath
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// /private/var/... 与 /var/... 视为同一路径
    static func comparable(_ path: String) -> String {
        for prefix in ["/private/var/", "/private/tmp/"] where path.hasPrefix(prefix) {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    /// 当前用户的每用户临时目录根，例如 /var/folders/xx/yyyy
    static var darwinUserRoot: String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_DIR, &buf, buf.count) > 0 else { return nil }
        var p = String(cString: buf)
        while p.hasSuffix("/") { p.removeLast() }
        return (p as NSString).deletingLastPathComponent
    }

    /// 目录（递归）中正被某个进程打开或映射的文件（借助系统自带的 lsof +D）。无法判断时返回 nil。
    static func openFiles(under dir: String) -> [String]? {
        let lsof = "/usr/sbin/lsof"
        guard FileManager.default.isExecutableFile(atPath: lsof) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: lsof)
        p.arguments = ["-w", "-F", "n", "+D", dir]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        // 退出码 1 表示没有任何文件被打开
        guard p.terminationStatus == 0 || p.terminationStatus == 1 else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n")
            .filter { $0.hasPrefix("n") }.map { comparable(String($0.dropFirst())) }
    }

    /// 由 bundle id 或文件夹名猜出 App 的显示名称
    static func appName(forBundleID id: String) -> String? {
        guard id.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

// MARK: - 安全检查：哪些路径绝不允许删除

enum CleanupSafety {
    private static let home = FS.home

    /// 这些目录本身绝不删除（但其中的子项可以）
    private static let protectedExact: Set<String> = Set([
        "", "/Library", "/Library/Caches", "/Library/Application Support", "/Library/Containers",
        "/Library/Group Containers", "/Library/Developer", "/Library/Logs", "/Library/Preferences",
        "/Documents", "/Desktop", "/Downloads", "/Pictures", "/Movies", "/Music", "/Public",
        "/Applications", "/.Trash", "/.config", "/.local", "/.cache", "/.npm", "/.cargo", "/.codex",
        "/.claude", "/.vscode", "/.cursor", "/Library/Application Support/Code",
    ].map { home + $0 })

    /// 这些目录及其中的一切都不删除
    private static let protectedTrees: [String] = [
        "/Library/Keychains", "/Library/Mobile Documents", "/Library/CloudStorage", "/Library/Mail",
        "/Library/Messages", "/Library/Accounts", "/Library/Cookies", "/Library/Preferences",
        "/Library/Photos", "/Library/Calendars", "/Library/Safari", "/.ssh", "/.gnupg",
        "/Pictures/Photos Library.photoslibrary",
    ].map { home + $0 }

    static func isDeletable(_ raw: String) -> Bool {
        let p = FS.expand(raw)
        guard p.hasPrefix("/"), !p.contains("/../") else { return false }
        let cmp = FS.comparable(p)
        let allowedRoots = [home + "/", "/var/folders/", "/tmp/claude-"]
        guard allowedRoots.contains(where: { cmp.hasPrefix($0) }) else { return false }
        if cmp.hasPrefix("/var/folders/") && cmp.split(separator: "/").count < 6 { return false }
        if protectedExact.contains(p) { return false }
        if protectedTrees.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { return false }
        if p == Bundle.main.bundlePath || Bundle.main.bundlePath.hasPrefix(p + "/") { return false }
        return true
    }
}

// MARK: - 内置清理规则

/// 根据常见的「空间大户」找出可以清理的内容。全部在后台线程运行。
enum CleanupRules {
    static let minSize: Int64 = 20_000_000
    private static var home: String { FS.home }

    /// - fullDiskAccess: 没有「完全磁盘访问权限」时跳过下载、桌面、废纸篓、设备备份等受保护位置，
    ///   以免 macOS 在检查途中弹窗询问（弹窗会让检查卡住直到用户回应）
    static func discover(fullDiskAccess: Bool = DiskAnalyzer.hasFullDiskAccess,
                         progress: (String) -> Void, isCancelled: () -> Bool) -> [CleanupCandidate] {
        var steps: [(String, () -> [CleanupCandidate])] = [
            ("应用缓存", appCaches),
            ("浏览器临时副本", browserClones),
            ("编辑器与扩展", editors),
            ("开发工具缓存", devCaches),
            ("安装包与备份", { installers(includeProtected: fullDiskAccess) }),
            ("AI 工具残留", aiLeftovers),
            ("日志", logs),
        ]
        if fullDiskAccess { steps.append(("废纸篓", trash)) }
        var result: [CleanupCandidate] = []
        for (name, step) in steps {
            if isCancelled() { break }
            progress(name)
            result += step().filter { $0.size >= minSize }
        }
        return result
    }

    // 应用缓存：~/Library/Caches 下每个 App 一项
    static func appCaches() -> [CleanupCandidate] {
        let skip: Set<String> = ["CloudKit", "GeoServices", "FamilyCircle", "Metadata"]
        return FS.children(home + "/Library/Caches").compactMap { p in
            let name = (p as NSString).lastPathComponent
            guard FS.isDir(p), !name.hasPrefix("com.apple."), !skip.contains(name) else { return nil }
            let size = FS.size(p)
            guard size >= minSize else { return nil }
            // xxx.ShipIt 是 Squirrel 框架（VS Code、Slack 等）下载的更新包
            let isUpdate = name.hasSuffix(".ShipIt")
            let bundleID = isUpdate ? String(name.dropLast(".ShipIt".count)) : name
            let title = (FS.appName(forBundleID: bundleID) ?? bundleID) + (isUpdate ? " 更新下载缓存" : " 缓存")
            return CleanupCandidate(
                id: p, category: "应用缓存", title: title,
                detail: "App 的缓存文件，删除后会按需重新生成。App 正在运行时可能很快又写入一部分。",
                paths: [p], size: size, risk: .safe)
        }
    }

    // Chrome / Edge 等 Chromium 浏览器为代码签名校验复制的自身副本
    static func browserClones() -> [CleanupCandidate] {
        guard let root = FS.darwinUserRoot else { return [] }
        return FS.children(root + "/X").compactMap { group in
            let groupName = (group as NSString).lastPathComponent
            guard groupName.hasSuffix(".code_sign_clone") else { return nil }
            // 正在运行的浏览器会映射其中一份副本里的文件；无法判断时整组跳过
            guard let open = FS.openFiles(under: group) else { return nil }
            let stale = FS.children(group).filter { clone in
                let prefix = FS.comparable(clone) + "/"
                return !open.contains { $0.hasPrefix(prefix) }
            }
            guard !stale.isEmpty else { return nil }
            let bundleID = String(groupName.dropLast(".code_sign_clone".count))
            let app = FS.appName(forBundleID: bundleID) ?? bundleID
            return CleanupCandidate(
                id: group, category: "浏览器临时副本", title: "\(app) 遗留的旧副本（\(stale.count) 份）",
                detail: "Chromium 内核的浏览器每次启动或更新会在临时目录复制一份自身，旧副本经常不会被删掉。正在使用的副本已自动排除。这些副本与原 App 共享 APFS 数据块，实际释放的空间可能比显示的少。",
                paths: stale, size: FS.size(stale), risk: .safe)
        }
    }

    // VS Code 及其衍生编辑器
    static func editors() -> [CleanupCandidate] {
        let list: [(name: String, dotDir: String, support: String, app: String)] = [
            ("VS Code", ".vscode", "Code", "/Applications/Visual Studio Code.app"),
            ("VS Code Insiders", ".vscode-insiders", "Code - Insiders",
             "/Applications/Visual Studio Code - Insiders.app"),
            ("Cursor", ".cursor", "Cursor", "/Applications/Cursor.app"),
            ("Windsurf", ".windsurf", "Windsurf", "/Applications/Windsurf.app"),
        ]
        var out: [CleanupCandidate] = []
        for e in list {
            // 1. 升级后被标记为过时、但还留在磁盘上的旧版扩展
            let extDir = home + "/\(e.dotDir)/extensions"
            if let data = FileManager.default.contents(atPath: extDir + "/.obsolete"),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let dirs = obj.keys.sorted().map { extDir + "/" + $0 }.filter(FS.isDir)
                if !dirs.isEmpty {
                    out.append(CleanupCandidate(
                        id: extDir + "/.obsolete", category: "编辑器与扩展",
                        title: "\(e.name) 已被替换的旧版扩展（\(dirs.count) 个）",
                        detail: "扩展自动更新后，旧版本被标记为过时但没有删除。编辑器已经不再使用它们。",
                        paths: dirs, size: FS.size(dirs), risk: .safe))
                }
            }

            let support = home + "/Library/Application Support/\(e.support)"
            guard FS.isDir(support) else { continue }

            // 2. 扩展安装包缓存
            let vsix = support + "/CachedExtensionVSIXs"
            if FS.isDir(vsix) {
                out.append(CleanupCandidate(
                    id: vsix, category: "编辑器与扩展", title: "\(e.name) 扩展安装包缓存",
                    detail: "下载扩展时留下的安装包，扩展装好后就不再需要。",
                    paths: [vsix], size: FS.size(vsix), risk: .safe))
            }

            // 3. 旧版本编辑器的代码缓存（保留当前版本和最近使用的一份）
            let cached = FS.children(support + "/CachedData").filter(FS.isDir)
            if cached.count > 1 {
                var keep = Set<String>()
                if let data = FileManager.default.contents(atPath: e.app + "/Contents/Resources/app/product.json"),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let commit = obj["commit"] as? String {
                    keep.insert(support + "/CachedData/" + commit)
                }
                if let newest = cached.max(by: { (FS.mtime($0) ?? .distantPast) < (FS.mtime($1) ?? .distantPast) }) {
                    keep.insert(newest)
                }
                let old = cached.filter { !keep.contains($0) }
                if !old.isEmpty {
                    out.append(CleanupCandidate(
                        id: support + "/CachedData", category: "编辑器与扩展",
                        title: "\(e.name) 旧版本的代码缓存（\(old.count) 份）",
                        detail: "每次编辑器升级都会生成一份新的代码缓存，旧版本的缓存不会再被使用。",
                        paths: old, size: FS.size(old), risk: .safe))
                }
            }

            // 4. 很久没打开的工作区的本地状态
            let cutoff = Date().addingTimeInterval(-90 * 86_400)
            let stale = FS.children(support + "/User/workspaceStorage").filter {
                FS.isDir($0) && (FS.newestMTime($0) ?? .distantFuture) < cutoff
            }
            if !stale.isEmpty {
                out.append(CleanupCandidate(
                    id: support + "/User/workspaceStorage", category: "编辑器与扩展",
                    title: "\(e.name) 超过 90 天未打开的工作区数据（\(stale.count) 个）",
                    detail: "每个打开过的项目的本地状态（打开的标签、本地历史、扩展数据等）。重新打开项目时会重建，但这些旧状态会丢失。",
                    paths: stale, size: FS.size(stale), risk: .review))
            }
        }
        return out
    }

    // 包管理器、编译器的下载缓存和中间产物
    static func devCaches() -> [CleanupCandidate] {
        let items: [(String, String, String, CleanupRisk)] = [
            ("npm 下载缓存", "/.npm/_cacache", "npm 安装包的下载缓存，需要时会重新下载。", .safe),
            ("uv 缓存", "/.cache/uv", "Python 包管理器 uv 的缓存，需要时会重新下载。", .safe),
            ("pip 缓存", "/.cache/pip", "pip 的下载缓存，需要时会重新下载。", .safe),
            ("Gradle 缓存", "/.gradle/caches", "Gradle 的依赖和构建缓存，下次构建会重新下载，首次构建会变慢。", .safe),
            ("Cargo 下载缓存", "/.cargo/registry/cache", "Rust crate 的压缩包缓存，需要时会重新下载。", .safe),
            ("Go 模块下载缓存", "/go/pkg/mod/cache/download", "Go 模块的下载缓存，需要时会重新下载。", .safe),
            ("Xcode 编译中间产物（DerivedData）", "/Library/Developer/Xcode/DerivedData",
             "Xcode 的索引和编译中间文件，下次构建会重新生成。", .safe),
            ("模拟器缓存", "/Library/Developer/CoreSimulator/Caches", "iOS 模拟器的缓存，需要时会重新生成。", .safe),
            ("iOS 设备调试支持文件", "/Library/Developer/Xcode/iOS DeviceSupport",
             "连接真机调试时下载的系统符号文件。旧系统版本的通常不再需要，再次连接对应设备时会重新下载。", .review),
            ("pnpm 存储", "/Library/pnpm/store", "pnpm 的全局包存储。删除后各项目需要重新安装依赖。", .review),
        ]
        var out: [CleanupCandidate] = items.compactMap { title, rel, detail, risk in
            let p = home + rel
            guard FS.isDir(p) else { return nil }
            return CleanupCandidate(id: p, category: "开发工具缓存", title: title, detail: detail,
                                    paths: [p], size: FS.size(p), risk: risk)
        }

        // conda：只删 pkgs 里的安装包压缩文件（相当于 conda clean --tarballs）
        let condaRoots = ["/miniconda3", "/anaconda3", "/miniforge3", "/mambaforge", "/opt/miniconda3"]
            .map { home + $0 } + ["/opt/homebrew/Caskroom/miniconda/base", "/opt/miniconda3", "/opt/anaconda3"]
        for root in condaRoots where FS.isDir(root + "/pkgs") {
            let tarballs = FS.children(root + "/pkgs").filter { $0.hasSuffix(".conda") || $0.hasSuffix(".tar.bz2") }
            guard !tarballs.isEmpty else { continue }
            out.append(CleanupCandidate(
                id: root + "/pkgs#tarballs", category: "开发工具缓存",
                title: "conda 安装包压缩文件（\(FS.abbreviate(root))）",
                detail: "conda 安装完成后留下的压缩包，等同于 conda clean --tarballs，不影响已有环境。",
                paths: tarballs, size: FS.size(tarballs), risk: .safe))
        }
        return out
    }

    // 安装镜像、安装包、设备备份
    static func installers(includeProtected: Bool) -> [CleanupCandidate] {
        var out: [CleanupCandidate] = []
        let exts: Set<String> = ["iso", "dmg", "pkg", "xip", "ipsw", "img"]
        let dirs = (includeProtected ? ["/Downloads", "/Desktop"] : []) + ["/Library/Parallels/Downloads"]
        for dir in dirs.map({ home + $0 }) {
            for p in FS.children(dir) where !FS.isDir(p) {
                guard exts.contains((p as NSString).pathExtension.lowercased()) else { continue }
                let size = FS.size(p)
                guard size >= 200_000_000 else { continue }
                out.append(CleanupCandidate(
                    id: p, category: "安装包与备份", title: (p as NSString).lastPathComponent,
                    detail: "安装镜像或安装包。装好之后一般不再需要，需要时可以重新下载。",
                    paths: [p], size: size, risk: .review))
            }
        }
        let ipsw = home + "/Library/iTunes/iPhone Software Updates"
        if FS.isDir(ipsw) {
            out.append(CleanupCandidate(
                id: ipsw, category: "安装包与备份", title: "iPhone / iPad 系统更新包",
                detail: "通过 Mac 更新设备时下载的固件，更新完成后不再需要。",
                paths: [ipsw], size: FS.size(ipsw), risk: .safe))
        }
        let backups = includeProtected ? FS.children(home + "/Library/Application Support/MobileSync/Backup") : []
        for backup in backups where FS.isDir(backup) {
            let date = FS.newestMTime(backup).map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "未知日期"
            out.append(CleanupCandidate(
                id: backup, category: "安装包与备份", title: "iPhone / iPad 本地备份（\(date)）",
                detail: "设备的完整本地备份。删除后无法再从这份备份恢复设备，请确认已有更新的备份或使用 iCloud 备份。",
                paths: [backup], size: FS.size(backup), risk: .review))
        }
        return out
    }

    // Claude Code / Codex 等 AI 编程工具留下的临时目录和旧记录
    static func aiLeftovers() -> [CleanupCandidate] {
        var out: [CleanupCandidate] = []
        let dayAgo = Date().addingTimeInterval(-86_400)
        for dir in FS.children("/private/tmp/claude-\(getuid())/s") where FS.isDir(dir) {
            let newest = ([dir] + FS.children(dir).flatMap { [$0] + FS.children($0) }).compactMap(FS.mtime).max()
            guard let newest, newest < dayAgo else { continue }
            out.append(CleanupCandidate(
                id: dir, category: "AI 工具残留",
                title: "Claude Code 会话临时目录（\(newest.formatted(date: .abbreviated, time: .shortened)) 后未改动）",
                detail: "Claude Code 会话的临时工作目录（编译产物、测试文件等）。如果对应的会话还要继续，删除后它需要重新生成这些文件。",
                paths: [dir], size: FS.size(dir), risk: .review))
        }

        // Codex：60 天前的会话记录
        let cutoff = Calendar.current.date(byAdding: .day, value: -60, to: Date()) ?? Date()
        var oldMonths: [String] = []
        for year in FS.children(home + "/.codex/sessions") where FS.isDir(year) {
            for month in FS.children(year) where FS.isDir(month) {
                let y = Int((year as NSString).lastPathComponent) ?? 0
                let m = Int((month as NSString).lastPathComponent) ?? 0
                guard y > 0, m > 0,
                      let end = Calendar.current.date(from: DateComponents(year: y, month: m + 1, day: 1)),
                      end < cutoff else { continue }
                oldMonths.append(month)
            }
        }
        if !oldMonths.isEmpty {
            out.append(CleanupCandidate(
                id: home + "/.codex/sessions", category: "AI 工具残留",
                title: "Codex 两个月前的会话记录（\(oldMonths.count) 个月）",
                detail: "Codex 保存的历史会话。删除后无法再恢复或查看这些旧会话。",
                paths: oldMonths, size: FS.size(oldMonths), risk: .review))
        }
        return out
    }

    static func logs() -> [CleanupCandidate] {
        FS.children(home + "/Library/Logs").compactMap { p in
            guard FS.isDir(p) else { return nil }
            let size = FS.size(p)
            guard size >= 50_000_000 else { return nil }
            return CleanupCandidate(
                id: p, category: "日志", title: "\((p as NSString).lastPathComponent) 日志",
                detail: "App 写下的运行日志和崩溃报告，只有排查问题时才用得到。",
                paths: [p], size: size, risk: .safe)
        }
    }

    static func trash() -> [CleanupCandidate] {
        let items = FS.children(home + "/.Trash").filter { !$0.hasSuffix("/.DS_Store") }
        guard !items.isEmpty else { return [] }
        var c = CleanupCandidate(
            id: home + "/.Trash", category: "废纸篓", title: "清空废纸篓（\(items.count) 项）",
            detail: "废纸篓里的文件仍然占用空间，清空后无法恢复。",
            paths: items, size: FS.size(items), risk: .review)
        c.permanentOnly = true
        return [c]
    }
}
