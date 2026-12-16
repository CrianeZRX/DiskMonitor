import AppKit

/// 菜单中的一行：名称、使用率、进度条、阈值标记。纯 Core Graphics 绘制，开销极小。
final class VolumeRowView: NSView {
    private let info: VolumeInfo
    private let rule: VolumeRule?
    private let alerting: Bool
    var onClick: (() -> Void)?
    private var hovering = false

    init(info: VolumeInfo, rule: VolumeRule?, alerting: Bool) {
        self.info = info
        self.rule = rule
        self.alerting = alerting
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 58))
        toolTip = "点击查看「\(info.name)」的空间占用"
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var highlighted: Bool { hovering || enclosingMenuItem?.isHighlighted == true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    override func mouseUp(with event: NSEvent) {
        enclosingMenuItem?.menu?.cancelTracking()
        let action = onClick
        DispatchQueue.main.async { action?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let pad: CGFloat = 16
        let width = bounds.width - pad * 2 - 14   // 右侧留出 › 的位置
        let pct = info.usedPercent
        let hl = highlighted
        if hl {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        let primary: NSColor = hl ? .white : .labelColor
        let secondary: NSColor = hl ? NSColor.white.withAlphaComponent(0.8) : .secondaryLabelColor

        // 第一行：名称 + 百分比
        let nameFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let prefix = alerting ? "⚠️ " : ""
        (prefix + info.name as NSString).draw(at: NSPoint(x: pad, y: 6),
            withAttributes: [.font: nameFont, .foregroundColor: primary])
        let pctStr = Fmt.percent(pct) as NSString
        let pctAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: alerting && !hl ? NSColor.systemRed : secondary]
        let pw = pctStr.size(withAttributes: pctAttrs).width
        pctStr.draw(at: NSPoint(x: pad + width - pw, y: 7), withAttributes: pctAttrs)

        // 进度条
        let barRect = NSRect(x: pad, y: 27, width: width, height: 6)
        (hl ? NSColor.white.withAlphaComponent(0.3) : NSColor.quaternaryLabelColor).setFill()
        NSBezierPath(roundedRect: barRect, xRadius: 3, yRadius: 3).fill()
        let color: NSColor = alerting ? .systemRed : (pct >= 80 ? .systemOrange : .controlAccentColor)
        color.setFill()
        var fill = barRect
        fill.size.width = max(6, barRect.width * CGFloat(min(pct, 100) / 100))
        NSBezierPath(roundedRect: fill, xRadius: 3, yRadius: 3).fill()

        // 阈值刻度（仅百分比模式）
        if let r = rule, r.enabled, r.mode == .usedPercent {
            let x = barRect.minX + barRect.width * CGFloat(min(r.value, 100) / 100)
            primary.withAlphaComponent(0.7).setFill()
            NSRect(x: x - 0.75, y: barRect.minY - 3, width: 1.5, height: barRect.height + 6).fill()
        }

        // 第三行：明细
        var detail = "剩余 \(Fmt.bytes(info.available)) / 共 \(Fmt.bytes(info.total))"
        if let r = rule, r.enabled {
            detail += " · 阈值 \(r.conditionText)"
        } else {
            detail += " · 未监控"
        }
        (detail as NSString).draw(at: NSPoint(x: pad, y: 39), withAttributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: secondary])

        // 右侧提示可点击
        let chevron = "›" as NSString
        chevron.draw(at: NSPoint(x: bounds.width - pad - 6, y: 20), withAttributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: secondary])
    }
}
