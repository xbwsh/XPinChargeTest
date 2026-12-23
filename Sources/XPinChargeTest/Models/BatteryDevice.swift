import Foundation

/// 统一的设备电量模型。所有平台的数据源都映射到该结构。
struct BatteryDevice: Identifiable, Hashable, Codable {
    var id: String { deviceID }

    let deviceID: String
    let deviceName: String
    let deviceType: String
    let deviceModel: String?
    let batteryLevel: Int
    let chargingState: ChargingState
    let acPowered: Bool
    let lastUpdate: Date?
    let sourceID: String

    /// 是否为 iOS 设备（iPhone / iPad / iPod touch）
    var isIOS: Bool {
        let t = deviceType.lowercased()
        if t == "iphone" || t == "ipad" || t == "ipod" || t == "ipod touch" { return true }
        if let m = deviceModel?.lowercased() {
            return m.hasPrefix("iphone") || m.hasPrefix("ipad") || m.hasPrefix("ipod")
        }
        return false
    }

    /// 只保留设备身份与最后成功时间，避免失败时继续展示旧电量。
    var unavailable: BatteryDevice {
        BatteryDevice(deviceID: id, deviceName: deviceName, deviceType: deviceType, deviceModel: deviceModel,
                      batteryLevel: -1, chargingState: .unknown, acPowered: false, lastUpdate: lastUpdate, sourceID: sourceID)
    }

    var levelText: String {
        batteryLevel < 0 ? "—" : "\(batteryLevel)%"
    }
}

enum ChargingState: String, Codable, CaseIterable {
    case charging = "充电中"
    case full = "已充满"
    case paused = "已暂停"
    case connected = "已接电源"
    case discharging = "放电中"
    case unknown = "未知"
}

/// 一次采样记录。每条记录对应一个设备在一个采样时刻的状态。
struct BatterySample: Identifiable, Codable, Equatable {
    let id: UUID
    let index: Int
    let timestamp: Date
    let elapsedSeconds: Double
    let deviceID: String
    let deviceName: String
    let batteryLevel: Int
    let chargingState: ChargingState
    let acPowered: Bool
    let deviceLastUpdate: Date?
    let dataAgeSeconds: Double?
    let isStale: Bool
    let sourceID: String

    /// 电量是否有效（设备离线时记为 -1）
    var hasValidLevel: Bool { !isStale && batteryLevel >= 0 && batteryLevel <= 100 }

    var levelText: String { hasValidLevel ? "\(batteryLevel)%" : "—" }
}
