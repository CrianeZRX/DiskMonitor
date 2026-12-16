import Foundation

/// 目录树中的一个节点。为控制内存，扫描时只保留「足够大」的文件/目录，
/// 其余小文件合并成一个汇总项；小目录只保留自身大小，点进去时再按需细扫。
final class DiskNode: Identifiable, @unchecked Sendable {
    enum Kind { case directory, file, aggregate, other }

    let name: String
    let kind: Kind
    var size: Int64 = 0
    var fileCount = 0
    var children: [DiskNode] = []
    /// 子项在扫描时被裁剪掉了，进入时需要重新细扫
    var isPruned = false
    weak var parent: DiskNode?
    /// 仅根节点有：扫描起点的绝对路径
    var rootPath: String?

    // 扫描过程中的临时状态（均在扫描锁内读写）
    fileprivate var smallSize: Int64 = 0
    fileprivate var smallCount = 0
    /// 尚未完成的工作数：自身目录列表 1 个 + 未完成的子目录数
    fileprivate var pending = 1
    /// 扫描期间对父节点的强引用（父节点此时还未挂到祖父节点上）
    fileprivate var scanParent: DiskNode?

    init(name: String, kind: Kind) {
        self.name = name
        self.kind = kind
    }

    var path: String {
        if let rootPath { return rootPath }
        guard let parent else { return name }
        let p = parent.path
        return p.hasSuffix("/") ? p + name : p + "/" + name
    }

    var isNavigable: Bool { kind == .directory && (isPruned || !children.isEmpty) }
    var hasRealPath: Bool { kind == .directory || kind == .file }
}

struct ScanProgress {
    var files: Int
    var cloudSkipped: Int
    var bytes: Int64
    var errors: Int
    var currentPath: String
    var topLevel: [DiskNode]
}

struct ScanResult {
    let root: DiskNode
    let files: Int
    let cloudSkipped: Int
    let errors: Int
}

/// 多线程目录扫描器。
/// - 以「一个目录」为工作单元，多个线程并行读取；每个目录用 getattrlistbulk 一次批量取回
///   所有条目的类型、大小、标志位，比逐个 lstat 少得多的系统调用。
/// - 不跟随符号链接、硬链接只计一次、按实际占用空间（allocsize）统计。
/// - 不触发 iCloud / 文件提供程序的按需下载，仅在云端的项目直接跳过。
final class TreeScanner: @unchecked Sendable {
    static let maxChildren = 300

    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }

    /// - Parameters:
    ///   - minKeep: 小于该字节数的文件合并为汇总项、小于该大小的目录不保留子树
    ///   - excludes: 跳过的绝对路径（例如其他挂载点）
    ///   - sameDevice: 不跨越到其他文件系统
    func scan(path rootPath: String, name: String, minKeep: Int64, excludes: Set<String>,
              sameDevice: Bool, progress: ((ScanProgress) -> Void)?) -> ScanResult? {
        var st = stat()
        guard lstat(rootPath, &st) == 0 else { return nil }

        let root = DiskNode(name: name, kind: .directory)
        root.rootPath = rootPath
        let job = ScanJob(scanner: self, root: root, rootPath: rootPath, minKeep: minKeep,
                          excludes: excludes, rootDevice: sameDevice ? st.st_dev : nil,
                          progress: progress)
        let workers = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 8))
        DispatchQueue.concurrentPerform(iterations: workers) { _ in job.workerLoop() }

        if isCancelled { return nil }
        return ScanResult(root: root, files: job.files, cloudSkipped: job.cloudSkipped, errors: job.errors)
    }

    /// 目录扫描完成时：裁剪小目录的子树、排序、汇总过多/过小的项
    fileprivate static func finalize(_ node: DiskNode, minKeep: Int64) {
        for child in node.children where child.kind == .directory && child.size < minKeep && !child.children.isEmpty {
            child.children = []
            child.isPruned = true
        }
        node.children.sort { $0.size > $1.size }

        if node.children.count > maxChildren {
            let rest = node.children[maxChildren...]
            let agg = DiskNode(name: "其余 \(rest.count) 项", kind: .aggregate)
            agg.size = rest.reduce(0) { $0 + $1.size }
            agg.fileCount = rest.reduce(0) { $0 + $1.fileCount }
            agg.parent = node
            node.children.removeSubrange(maxChildren...)
            node.children.append(agg)
        }
        if node.smallCount > 0 {
            let agg = DiskNode(name: "\(node.smallCount.formatted()) 个较小的文件", kind: .aggregate)
            agg.size = node.smallSize
            agg.fileCount = node.smallCount
            agg.parent = node
            node.children.append(agg)
            node.children.sort { $0.size > $1.size }
        }
        node.smallSize = 0
        node.smallCount = 0
    }

    /// 当前系统所有挂载点
    static func mountPoints() -> Set<String> {
        var buf: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&buf, MNT_NOWAIT)
        guard n > 0, let buf else { return [] }
        var result = Set<String>()
        for i in 0..<Int(n) {
            var m = buf[i]
            let p = withUnsafePointer(to: &m.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            result.insert(p)
        }
        return result
    }

    /// 扫描某个卷时应跳过的路径。系统盘 "/" 需要跨越 firmlink 进入数据卷，
    /// 因此不限制设备，改为显式排除其他挂载点和 /System/Volumes（避免重复统计）。
    static func excludes(forVolume path: String) -> (excludes: Set<String>, sameDevice: Bool) {
        guard path == "/" else { return ([], true) }
        var ex = mountPoints()
        ex.remove("/")
        ex.formUnion(["/System/Volumes", "/Volumes", "/dev", "/net", "/home"])
        return (ex, false)
    }
}

// MARK: - 并行扫描任务

private struct WorkItem {
    let node: DiskNode
    let path: String
}

/// 读取一个目录的结果（在锁外生成，再一次性合并进树）
private struct Listing {
    var subdirs: [WorkItem] = []
    var kept: [DiskNode] = []
    var files = 0
    var bytes: Int64 = 0
    var smallSize: Int64 = 0
    var smallCount = 0
    var errors = 0
    var cloudSkipped = 0
}

private struct InodeKey: Hashable { let dev: Int32; let ino: UInt64 }

private final class ScanJob: @unchecked Sendable {
    private static let bufferSize = 256 * 1024

    let scanner: TreeScanner
    let root: DiskNode
    let minKeep: Int64
    let excludes: Set<String>
    let rootDevice: Int32?
    let progress: ((ScanProgress) -> Void)?

    // 以下由 cond 保护
    private let cond = NSCondition()
    private var stack: [WorkItem]
    private var active = 0
    private var finished = false
    private(set) var files = 0
    private(set) var errors = 0
    private(set) var cloudSkipped = 0
    private var bytes: Int64 = 0
    private var lastReport = CFAbsoluteTimeGetCurrent()

    // 硬链接去重（很少触发，单独一把锁）
    private let linkLock = NSLock()
    private var seenLinks = Set<InodeKey>()

    init(scanner: TreeScanner, root: DiskNode, rootPath: String, minKeep: Int64, excludes: Set<String>,
         rootDevice: Int32?, progress: ((ScanProgress) -> Void)?) {
        self.scanner = scanner
        self.root = root
        self.minKeep = minKeep
        self.excludes = excludes
        self.rootDevice = rootDevice
        self.progress = progress
        self.stack = [WorkItem(node: root, path: rootPath)]
    }

    func workerLoop() {
        // 禁止本线程触发 iCloud / 文件提供程序的按需下载，否则读取「仅在云端」的目录会长时间阻塞
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                       IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer {
            if previous >= 0 {
                setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previous)
            }
        }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.bufferSize, alignment: 16)
        defer { buffer.deallocate() }

        while true {
            // 取任务
            cond.lock()
            while stack.isEmpty && !finished {
                if active == 0 {
                    finished = true
                    cond.broadcast()
                    break
                }
                cond.wait()
            }
            if finished {
                cond.unlock()
                return
            }
            let item = stack.removeLast()
            active += 1
            cond.unlock()

            if scanner.isCancelled {
                cond.lock()
                finished = true
                stack.removeAll()
                active -= 1
                cond.broadcast()
                cond.unlock()
                return
            }

            // 读目录（锁外，耗时部分）
            let listing = list(item, buffer: buffer)

            // 合并进树
            var report: ScanProgress?
            cond.lock()
            merge(listing, into: item.node)
            stack.append(contentsOf: listing.subdirs)
            active -= 1
            if !listing.subdirs.isEmpty {
                cond.broadcast()
            } else if stack.isEmpty && active == 0 {
                finished = true
                cond.broadcast()
            }
            if let _ = progress {
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastReport >= 0.3 {
                    lastReport = now
                    report = ScanProgress(files: files, cloudSkipped: cloudSkipped, bytes: bytes, errors: errors,
                                          currentPath: item.path, topLevel: root.children)
                }
            }
            cond.unlock()
            if let report { progress?(report) }
        }
    }

    /// 在锁内调用：把一个目录的列表结果并入树，并在目录及其祖先全部完成时逐级收尾
    private func merge(_ l: Listing, into node: DiskNode) {
        files += l.files
        bytes += l.bytes
        errors += l.errors
        cloudSkipped += l.cloudSkipped

        node.size += l.bytes
        node.fileCount += l.files
        node.children.append(contentsOf: l.kept)
        node.smallSize += l.smallSize
        node.smallCount += l.smallCount
        node.pending += l.subdirs.count
        node.pending -= 1   // 自身列表已完成

        var n = node
        while n.pending == 0 {
            TreeScanner.finalize(n, minKeep: minKeep)
            guard let p = n.scanParent else { break }   // 根节点完成
            n.scanParent = nil
            n.parent = p
            p.size += n.size
            p.fileCount += n.fileCount
            p.children.append(n)
            p.pending -= 1
            n = p
        }
    }

    /// 在锁外调用：用 getattrlistbulk 读取一个目录的全部条目
    private func list(_ item: WorkItem, buffer: UnsafeMutableRawPointer) -> Listing {
        var l = Listing()
        let fd = open(item.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            l.errors = 1
            return l
        }
        defer { close(fd) }

        var attrs = attrlist()
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_ERROR) | attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FLAGS) | attrgroup_t(ATTR_CMN_FILEID)
        attrs.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE)

        let parentPath = item.path.hasSuffix("/") ? item.path : item.path + "/"
        let typeDir = fsobj_type_t(VDIR.rawValue)
        let typeReg = fsobj_type_t(VREG.rawValue)
        let dataless = UInt32(SF_DATALESS)

        while true {
            let count = getattrlistbulk(fd, &attrs, buffer, Self.bufferSize, 0)
            if count < 0 { l.errors += 1; break }
            if count == 0 { break }

            var entry = buffer
            for _ in 0..<Int(count) {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                let next = entry + length
                defer { entry = next }

                var cur = entry + 4
                let returned = cur.loadUnaligned(as: attribute_set_t.self)
                cur += MemoryLayout<attribute_set_t>.size

                // 字段顺序：ERROR 紧随 RETURNED_ATTRS，其余按属性位从小到大
                if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
                    let err = cur.loadUnaligned(as: UInt32.self)
                    cur += 4
                    if err != 0 { l.errors += 1; continue }
                }
                var namePtr: UnsafePointer<CChar>?
                if returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
                    let ref = cur.loadUnaligned(as: attrreference_t.self)
                    namePtr = UnsafePointer((cur + Int(ref.attr_dataoffset)).assumingMemoryBound(to: CChar.self))
                    cur += MemoryLayout<attrreference_t>.size
                }
                var device: Int32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 {
                    device = cur.loadUnaligned(as: Int32.self)
                    cur += 4
                }
                var type: fsobj_type_t = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                    type = cur.loadUnaligned(as: fsobj_type_t.self)
                    cur += 4
                }
                var flags: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 {
                    flags = cur.loadUnaligned(as: UInt32.self)
                    cur += 4
                }
                var fileID: UInt64 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
                    fileID = cur.loadUnaligned(as: UInt64.self)
                    cur += 8
                }
                var linkCount: UInt32 = 1
                if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 {
                    linkCount = cur.loadUnaligned(as: UInt32.self)
                    cur += 4
                }
                var allocSize: Int64 = 0
                if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 {
                    allocSize = cur.loadUnaligned(as: Int64.self)
                    cur += 8
                }

                if type == typeDir {
                    guard let namePtr else { continue }
                    if flags & dataless != 0 {          // 仅在云端：不占本地空间，跳过
                        l.cloudSkipped += 1
                        continue
                    }
                    if let rootDevice, device != rootDevice { continue }   // 其他文件系统
                    let name = String(cString: namePtr)
                    let path = parentPath + name
                    if excludes.contains(path) { continue }
                    let child = DiskNode(name: name, kind: .directory)
                    child.scanParent = item.node
                    l.subdirs.append(WorkItem(node: child, path: path))
                } else {
                    if flags & dataless != 0 { l.cloudSkipped += 1 }
                    if type == typeReg, linkCount > 1 {
                        let inserted = linkLock.withLock {
                            seenLinks.insert(InodeKey(dev: device, ino: fileID)).inserted
                        }
                        if !inserted { continue }
                    }
                    l.files += 1
                    l.bytes += allocSize
                    if allocSize >= minKeep, allocSize > 0, let namePtr {
                        let node = DiskNode(name: String(cString: namePtr), kind: .file)
                        node.size = allocSize
                        node.fileCount = 1
                        node.parent = item.node
                        l.kept.append(node)
                    } else {
                        l.smallSize += allocSize
                        l.smallCount += 1
                    }
                }
            }
        }
        return l
    }
}
