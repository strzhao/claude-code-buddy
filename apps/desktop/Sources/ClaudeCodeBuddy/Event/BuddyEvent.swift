import CoreGraphics
import Foundation

struct SessionEvent {
    let sessionId: String
    let info: SessionInfo
}

struct StateChangeEvent {
    let sessionId: String
    let newState: EntityState
    let toolDescription: String?
    let label: String?
    /// C-NO-NOTIFY：后台任务不产生主动提醒（NotificationManager/SoundManager 过滤依据）
    var isHeadless: Bool = false
    /// 用户手动隐藏该会话的小猫咪时同步静音（不弹通知、不出提示音）
    var isCatHidden: Bool = false

    /// 统一静音口径：后台任务或用户手动隐藏小猫咪
    var isMuted: Bool { isHeadless || isCatHidden }
}

struct LabelChangeEvent {
    let sessionId: String
    let newLabel: String
}

struct FoodSpawnEvent {
    let nearX: CGFloat
}

struct UpdateAvailableEvent {
    let currentVersion: String
    let newVersion: String
    let htmlURL: URL
}

// Placeholder types for task 008
enum WeatherState: String, CaseIterable {
    case clear, cloudy, rain, snow, wind
}

enum TimeOfDay: String, CaseIterable {
    case morning, afternoon, evening, night
}

extension WeatherState {
    var behaviorModifier: BehaviorModifier {
        switch self {
        case .clear:  return .clear
        case .cloudy: return .cloudy
        case .rain:   return .rain
        case .snow:   return .snow
        case .wind:   return .wind
        }
    }
}

extension TimeOfDay {
    static var current: TimeOfDay {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 6..<12: return .morning
        case 12..<18: return .afternoon
        case 18..<22: return .evening
        default:     return .night
        }
    }
}
