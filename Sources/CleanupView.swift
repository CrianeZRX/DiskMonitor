import SwiftUI

struct CleanupView: View {
    @ObservedObject var model: CleanupModel
    @ObservedObject private var aiConfig = AIConfig.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            aiBar
            Divider()
            if !model.hasFullDiskAccess {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield").foregroundStyle(.orange)
                    Text("未授予「完全磁盘访问权限」：已跳过下载、桌面、废纸篓和设备备份。AI 分析期间系统也可能弹窗询问访问权限。")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("去授权…") { DiskAnalyzer.openFullDiskAccessSettings() }
                        .buttonStyle(.link).font(.caption)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                Divider()
            }
            if model.isScanning && model.candidates.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    ProgressView()
                    Text("正在检查\(model.scanStep.isEmpty ? "" : "「\(model.scanStep)」")…").foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else if model.candidates.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "checkmark.seal").font(.system(size: 40)).foregroundStyle(.green)
                    Text("没有发现明显可以清理的内容").foregroundStyle(.secondary)
                    Text("可以试试上方的「AI 深入分析」，让本机的 Claude Code 或 Codex 再找找。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                list
            }
            Divider()
            footer
        }
        .frame(minWidth: 720, minHeight: 560)
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 28))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text("清理建议").font(.title3.weight(.semibold))
                if let v = model.volume {
                    Text("系统盘剩余 \(Fmt.bytes(v.available)) / 共 \(Fmt.bytes(v.total))"
                         + (model.candidates.isEmpty ? "" : " · 共找到 \(Fmt.bytes(model.totalSize)) 可清理"))
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer()
            if model.isScanning {
                ProgressView().controlSize(.small)
            }
            Button { model.scan(keepAI: true) } label: { Label("重新检查", systemImage: "arrow.clockwise") }
                .disabled(model.isScanning || model.isCleaning)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    // MARK: AI 栏

    private var aiBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "brain").foregroundStyle(.purple)
                switch model.ai {
                case .running(let e):
                    ProgressView().controlSize(.small)
                    Text("\(e.name) 正在只读分析…（通常需要 1–5 分钟）").font(.callout)
                    Spacer()
                    Button("停止") { model.stopAI() }
                case .done(let e, let added):
                    Text(added > 0 ? "\(e.name) 补充了 \(added) 项建议，见下方「AI 建议」（默认不勾选）"
                                   : "\(e.name) 没有找到更多值得清理的内容")
                        .font(.callout)
                    Spacer()
                    aiMenu(title: "再分析一次")
                case .failed(let msg):
                    Text(msg).font(.callout).foregroundStyle(.red).lineLimit(4).textSelection(.enabled)
                    Spacer()
                    aiMenu(title: "重试")
                case .idle:
                    Text("可选：让本机的 Claude Code 或 Codex 只读地检查一遍，找出规则没覆盖到的空间大户。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    aiMenu(title: "AI 深入分析")
                }
            }
            if case .running = model.ai {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(model.aiActivity.enumerated()), id: \.offset) { _, line in
                        Text(line).lineLimit(1).truncationMode(.tail)
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.leading, 26)
            }
            if let s = model.aiSummary, !s.isEmpty {
                Text(s).font(.callout).padding(.leading, 26).textSelection(.enabled)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color.purple.opacity(0.05))
    }

    private func aiMenu(title: String) -> some View {
        Menu(title) {
            ForEach(AIEngine.allCases) { e in
                let path = e.resolve(aiConfig.settings)
                Button(path == nil ? "\(e.name)（未找到）" : "用 \(e.name) 分析") { model.runAI(e) }
                    .disabled(path == nil)
            }
            Divider()
            Button("AI 设置…") { (NSApp.delegate as? AppDelegate)?.openSettings() }
        }
        .fixedSize()
        .disabled(model.isScanning)
    }

    // MARK: 列表

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
                ForEach(model.groups, id: \.category) { group in
                    Section {
                        ForEach(group.items) { c in
                            CandidateRow(candidate: c, selected: binding(for: c), model: model)
                        }
                    } header: {
                        HStack {
                            Text(group.category).font(.headline)
                            Spacer()
                            Text(Fmt.bytes(group.items.reduce(0) { $0 + $1.size }))
                                .foregroundStyle(.secondary).monospacedDigit()
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 10)
                        .padding(.bottom, 4)
                        .background(.background)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
    }

    private func binding(for c: CleanupCandidate) -> Binding<Bool> {
        Binding(get: { model.selection.contains(c.id) },
                set: { on in
                    if on { model.selection.insert(c.id) } else { model.selection.remove(c.id) }
                })
    }

    // MARK: 底部

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let msg = model.message {
                Text(msg).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack(spacing: 10) {
                Text("已选 \(model.selection.count) 项，共 \(Fmt.bytes(model.selectedSize))")
                    .monospacedDigit()
                Spacer()
                Button("只选可放心清理的") { model.selectAllSafe() }
                Button("全不选") { model.selection = [] }
                Button {
                    confirmAndClean()
                } label: {
                    if model.isCleaning {
                        ProgressView().controlSize(.small).padding(.horizontal, 20)
                    } else {
                        Text("清理所选…")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.selection.isEmpty || model.isCleaning || model.isScanning)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private func confirmAndClean() {
        let items = model.selectedItems
        guard !items.isEmpty else { return }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "清理 \(items.count) 项，共 \(Fmt.bytes(model.selectedSize))？"
        var lines = items.prefix(8).map { "• \($0.title)（\(Fmt.bytes($0.size))）" }
        if items.count > 8 { lines.append("…以及另外 \(items.count - 8) 项") }
        let hasReview = items.contains { $0.risk == .review || $0.source == .ai }
        a.informativeText = lines.joined(separator: "\n")
            + "\n\n移到废纸篓可以恢复，但要清空废纸篓后才真正释放空间；永久删除立即释放空间，无法恢复。"
            + (hasReview ? "\n\n⚠️ 其中包含需要你确认的项目，删除后不会自动重建。" : "")
            + (items.contains { $0.permanentOnly } ? "\n「清空废纸篓」总是永久删除。" : "")
        a.addButton(withTitle: "移到废纸篓")
        a.addButton(withTitle: "永久删除")
        a.addButton(withTitle: "取消")
        switch a.runModal() {
        case .alertFirstButtonReturn: model.clean(permanent: false)
        case .alertSecondButtonReturn: model.clean(permanent: true)
        default: break
        }
    }
}

// MARK: - 一行建议

private struct CandidateRow: View {
    let candidate: CleanupCandidate
    @Binding var selected: Bool
    @ObservedObject var model: CleanupModel
    @State private var hover = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: $selected).toggleStyle(.checkbox).labelsHidden().padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(candidate.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    badge
                }
                if !candidate.detail.isEmpty {
                    Text(candidate.detail)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                Text(pathText)
                    .font(.caption2).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            Text(Fmt.bytes(candidate.size))
                .monospacedDigit()
                .frame(width: 86, alignment: .trailing)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Color.primary.opacity(0.05) : .clear))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { selected.toggle() }
        .contextMenu {
            Button("在 Finder 中显示") { model.reveal(candidate) }
            Button(candidate.paths.count > 1 ? "拷贝全部路径" : "拷贝路径") { model.copyPaths(candidate) }
        }
        .help(candidate.paths.prefix(12).map(FS.abbreviate).joined(separator: "\n")
              + (candidate.paths.count > 12 ? "\n…" : ""))
    }

    private var pathText: String {
        let first = FS.abbreviate(candidate.paths.first ?? "")
        return candidate.paths.count > 1 ? "\(first) 等 \(candidate.paths.count) 项" : first
    }

    @ViewBuilder private var badge: some View {
        let (text, color): (String, Color) = {
            if candidate.source == .ai { return (candidate.risk == .safe ? "AI · 可重建" : "AI · 请确认", .purple) }
            return candidate.risk == .safe ? ("可放心清理", .green) : ("请确认", .orange)
        }()
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}
