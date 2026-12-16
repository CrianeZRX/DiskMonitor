import SwiftUI

private let palette: [Color] = [
    Color(red: 0.23, green: 0.51, blue: 0.96), Color(red: 0.55, green: 0.36, blue: 0.96),
    Color(red: 0.93, green: 0.29, blue: 0.60), Color(red: 0.98, green: 0.45, blue: 0.09),
    Color(red: 0.92, green: 0.70, blue: 0.03), Color(red: 0.13, green: 0.77, blue: 0.37),
    Color(red: 0.08, green: 0.72, blue: 0.65), Color(red: 0.39, green: 0.40, blue: 0.95),
]
private let restColor = Color.gray.opacity(0.45)

private func color(for node: DiskNode, at index: Int) -> Color {
    switch node.kind {
    case .aggregate, .other: return restColor
    default: return index < palette.count ? palette[index] : restColor
    }
}

struct AnalyzerView: View {
    @ObservedObject var model: DiskAnalyzer

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.showPermissionCard {
                PermissionCard(onScan: { model.start() })
            } else if model.isScanning {
                scanningBody
            } else if let current = model.current {
                resultBody(current)
            } else {
                emptyBody
            }
            Divider()
            footer
        }
        .frame(minWidth: 680, minHeight: 540)
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: model.volume.path == "/" ? "internaldrive.fill" : "externaldrive.fill")
                .font(.system(size: 30))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.volume.name).font(.title3.weight(.semibold))
                Text("已用 \(Fmt.bytes(model.volume.used)) / 共 \(Fmt.bytes(model.volume.total)) · 剩余 \(Fmt.bytes(model.volume.available))")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if model.isScanning {
                Button("停止") { model.cancel() }
            } else if !model.showPermissionCard {
                if model.volume.path == "/" {
                    Button {
                        (NSApp.delegate as? AppDelegate)?.openCleanup(scanSummary: model.scanSummary())
                    } label: { Label("清理建议", systemImage: "sparkles") }
                }
                Button { model.start() } label: { Label("重新扫描", systemImage: "arrow.clockwise") }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    // MARK: 扫描中：实时显示第一层

    private var scanningBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在扫描… 已统计 \(model.files.formatted()) 个文件，共 \(Fmt.bytes(model.bytes))")
                    .monospacedDigit()
            }
            Text(model.currentPath)
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
            DistributionBar(items: model.liveTop, total: model.bytes)
            NodeList(items: model.liveTop, total: model.bytes, model: model, interactive: false)
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
    }

    // MARK: 结果：面包屑 + 分布条 + 列表

    private func resultBody(_ current: DiskNode) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Button { model.goUp() } label: { Image(systemName: "chevron.left") }
                    .disabled(model.stack.isEmpty)
                    .help("返回上一级")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(model.breadcrumb.enumerated()), id: \.offset) { i, node in
                            if i > 0 {
                                Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
                            }
                            Button(node.name) { model.goTo(depth: i) }
                                .buttonStyle(.plain)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(i == model.breadcrumb.count - 1 ? Color.accentColor.opacity(0.15) : .clear,
                                            in: RoundedRectangle(cornerRadius: 5))
                                .fontWeight(i == model.breadcrumb.count - 1 ? .semibold : .regular)
                        }
                    }
                }
                Spacer()
                Text("\(Fmt.bytes(current.size)) · \(current.fileCount.formatted()) 个文件")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            DistributionBar(items: current.children, total: current.size)
            NodeList(items: current.children, total: current.size, model: model, interactive: true)
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
    }

    private var emptyBody: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "chart.bar.doc.horizontal").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("扫描已停止").foregroundStyle(.secondary)
            Button("开始扫描") { model.start() }.buttonStyle(.borderedProminent)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: 底部

    private var footer: some View {
        HStack(spacing: 10) {
            if let t = model.elapsed {
                Text("扫描完成，用时 \(Int(t.rounded())) 秒 · \(model.files.formatted()) 个文件"
                     + (model.cloudSkipped > 0 ? " · 跳过 \(model.cloudSkipped.formatted()) 个仅在 iCloud 的项目" : "")
                     + (model.errors > 0 ? " · \(model.errors.formatted()) 个项目无法读取" : ""))
                    .help("仅存于 iCloud 等云端的项目不占用本地空间，扫描时不会触发下载")
            } else {
                Text("单击文件夹进入下一层；右键可在 Finder 中显示")
            }
            Spacer()
            if !DiskAnalyzer.hasFullDiskAccess {
                Button("授予完全磁盘访问权限…") { DiskAnalyzer.openFullDiskAccessSettings() }
                    .buttonStyle(.link)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
    }
}

// MARK: - 分布条：当前层级前 8 项按占比横向排列

private struct DistributionBar: View {
    let items: [DiskNode]
    let total: Int64

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 1.5) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                    Rectangle()
                        .fill(seg.color)
                        .frame(width: max(2, geo.size.width * seg.fraction))
                        .help(seg.label)
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: 14)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private var segments: [(color: Color, fraction: CGFloat, label: String)] {
        guard total > 0 else { return [] }
        var result: [(Color, CGFloat, String)] = []
        var restSize: Int64 = 0
        for (i, n) in items.enumerated() {
            let c = color(for: n, at: i)
            if c == restColor || i >= palette.count {
                restSize += n.size
            } else if n.size > 0 {
                result.append((c, CGFloat(Double(n.size) / Double(total)), "\(n.name)：\(Fmt.bytes(n.size))"))
            }
        }
        if restSize > 0 {
            result.append((restColor, CGFloat(Double(restSize) / Double(total)), "其他：\(Fmt.bytes(restSize))"))
        }
        return result
    }
}

// MARK: - 列表

private struct NodeList: View {
    let items: [DiskNode]
    let total: Int64
    @ObservedObject var model: DiskAnalyzer
    let interactive: Bool

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, node in
                    NodeRow(node: node, total: total, color: color(for: node, at: i),
                            interactive: interactive, loading: model.loadingNode === node)
                        .onTapGesture { if interactive { model.open(node) } }
                        .contextMenu {
                            if node.hasRealPath {
                                Button("在 Finder 中显示") { model.reveal(node) }
                                Button("拷贝路径") { model.copyPath(node) }
                            }
                            if interactive && node.isNavigable {
                                Button("进入") { model.open(node) }
                            }
                        }
                }
            }
            .padding(.bottom, 8)
        }
    }
}

private struct NodeRow: View {
    let node: DiskNode
    let total: Int64
    let color: Color
    let interactive: Bool
    let loading: Bool
    @State private var hover = false

    private var fraction: Double { total > 0 ? min(1, Double(node.size) / Double(total)) : 0 }
    private var navigable: Bool { interactive && node.isNavigable }

    private var icon: String {
        switch node.kind {
        case .directory: return "folder.fill"
        case .file: return "doc.fill"
        case .aggregate: return "square.stack.3d.up.fill"
        case .other: return "questionmark.folder.fill"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 4, height: 26)
            Image(systemName: icon)
                .foregroundStyle(node.kind == .directory ? Color.accentColor : Color.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(node.name).lineLimit(1).truncationMode(.middle)
                if node.kind == .directory || node.kind == .aggregate {
                    Text("\(node.fileCount.formatted()) 个文件")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(color).frame(width: max(3, 130 * fraction))
            }
            .frame(width: 130, height: 6)
            Text(Fmt.bytes(node.size))
                .monospacedDigit()
                .frame(width: 86, alignment: .trailing)
            Text(String(format: "%.1f%%", fraction * 100))
                .monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)
            Group {
                if loading {
                    ProgressView().controlSize(.small)
                } else if navigable {
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                } else {
                    Color.clear
                }
            }
            .frame(width: 16)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(hover && navigable ? Color.primary.opacity(0.07) : .clear))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

// MARK: - 权限提示

private struct PermissionCard: View {
    let onScan: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "lock.shield").font(.system(size: 44)).foregroundStyle(Color.accentColor)
            Text("建议先授予「完全磁盘访问权限」").font(.title3.weight(.semibold))
            Text("macOS 会保护桌面、文稿、邮件、其他 App 的数据等位置。未授权时，扫描中可能多次弹出访问提示，部分目录也无法统计。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
            Text("系统设置 › 隐私与安全性 › 完全磁盘访问权限 → 打开「磁盘监控」（不在列表中可点 + 添加 /Applications/DiskMonitor.app），然后重启本 App。")
                .font(.callout)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack(spacing: 10) {
                Button("打开系统设置") { DiskAnalyzer.openFullDiskAccessSettings() }
                    .buttonStyle(.borderedProminent)
                Button("已授权，重启 App") { DiskAnalyzer.relaunch() }
                Button("直接扫描") { onScan() }
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }
}
