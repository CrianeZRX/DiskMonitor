import Foundation

/// 报警条件类型
enum ThresholdMode: String, Codable, CaseIterable, Identifiable {
    case usedPercent   // 已用百分比 ≥ X
    case freeGB        // 剩余空间 ≤ X GB

    var id: String { rawValue }
    var label: String { self == .usedPercent ? "已用 ≥" : "剩余 ≤" }
    var unit: String { self == .usedPercent ? "%" : "GB" }
    var defaultValue: Double { self == .usedPercent ? 90 : 20 }
    var maxValue: Double { self == .usedPercent ? 100 : 1_000_000 }
}

/// 某块磁盘的监控规则（以挂载路径为键）
struct VolumeRule: Codable, Equatable, Identifiable {
    var path: String
    var name: String
    var enabled: Bool
    var mode: ThresholdMode
    var value: Double

    var id: String { path }

    var conditionText: String {
        "\(mode.label) \(Fmt.number(value)) \(mode.unit)"
    }

    func isTriggered(by v: VolumeInfo) -> Bool {
        switch mode {
        case .usedPercent: return v.usedPercent >= value
        case .freeGB:      return Double(v.available) / 1_000_000_000 <= value
        }
    }
}

/// 一次读取到的磁盘容量快照
struct VolumeInfo: Equatable, Identifiable {
    let path: String
    let name: String
    let total: Int64
    let available: Int64

    var id: String { path }
    var used: Int64 { max(0, total - available) }
    var usedPercent: Double { total > 0 ? Double(used) / Double(total) * 100 : 0 }
}

struct AppConfig: Codable, Equatable {
    var rules: [String: VolumeRule] = [:]
    var intervalSeconds: Double = 300      // 检查间隔，默认 5 分钟
    var repeatMinutes: Double = 60         // 持续超限时重复提醒间隔，0 = 不重复
    var notifyRecovery: Bool = true
    var showDialog: Bool = false
    var showPercentInMenuBar: Bool = true
}

enum Fmt {
    static func bytes(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }
    static func percent(_ p: Double) -> String {
        String(format: "%.1f%%", p)
    }
    static func number(_ d: Double) -> String {
        d.rounded() == d ? String(Int(d)) : String(format: "%.1f", d)
    }
}
