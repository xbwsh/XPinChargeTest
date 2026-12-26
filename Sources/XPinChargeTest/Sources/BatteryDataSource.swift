import Foundation

/// 数据源状态。UI 直接展示这些文案，避免"看起来有数据但实际已失效"的情况。
enum SourceStatus: Equatable {
    case ready(String)
    case degraded(String)
    case unavailable(String)

    var message: String {
        switch self {
        case .ready(let s), .degraded(let s), .unavailable(let s): return s
        }
    }

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var isStale: Bool {
        if case .degraded = self { return true }
        return false
    }
}

struct SourceSnapshot {
    let devices: [BatteryDevice]
    let status: SourceStatus
    let fetchedAt: Date
}

/// 可插拔的数据源协议。后续 Android / 鸿蒙 数据源实现此协议即可接入，
/// 采样引擎、UI 与 CSV 导出无需改动。
protocol BatteryDataSource {
    var id: String { get }
    var displayName: String { get }
    func refresh() async -> SourceSnapshot
    func isActive(_ key: String) -> Bool
    func deactivate(_ key: String)
}

/// Sources with independently addressable readers do not need a platform-wide barrier.
protocol DeviceBatterySource: BatteryDataSource {
    func refreshDevice(_ key: String) async -> BatteryDevice?
}
