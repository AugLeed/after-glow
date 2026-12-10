import Combine
import Foundation

/// 提醒气泡落点（纯枚举，供真机判断贴光标 / 贴鼠标两种场景）。
public enum ReminderAnchorKind: String, Codable, CaseIterable, Equatable, Sendable {
    case caret
    case mouse
}

/// 内存态诊断汇总：只暴露状态枚举与计数，不含键位、时间戳、坐标、文本、
/// bundle id，也不落盘、不联网。应用重启即清空。
public final class AppDiagnostics: ObservableObject {

    @Published public private(set) var permission: PermissionState = .needsAccessibility
    @Published public private(set) var tap = TapDiagnostics()
    @Published public private(set) var caretSources: [CaretSource: Int] = [:]
    @Published public private(set) var caret = CaretDiagnostics()
    @Published public private(set) var audio = AudioStatus.idle
    @Published public private(set) var audioCounters = AudioCounters()
    /// 提醒气泡两种落点的触发计数（有键入贴光标 / 无键入贴鼠标）。
    @Published public private(set) var reminderAnchors: [ReminderAnchorKind: Int] = [:]

    public init() {}

    /// 清零（仅诊断内存态，不影响功能状态）。
    public func reset() {
        permission = .needsAccessibility
        tap = TapDiagnostics()
        caret = CaretDiagnostics()
        caretSources = [:]
        audio = .idle
        audioCounters = AudioCounters()
        reminderAnchors = [:]
    }

    public func updatePermission(_ state: PermissionState) {
        if permission != state { permission = state }
    }

    public func updateTap(_ diagnostics: TapDiagnostics) {
        tap = diagnostics
    }

    public func recordCaretSource(_ source: CaretSource) {
        caretSources[source, default: 0] += 1
    }

    public func updateCaret(_ diagnostics: CaretDiagnostics) {
        caret = diagnostics
        caretSources = diagnostics.successes
    }

    public func recordReminderAnchor(_ kind: ReminderAnchorKind) {
        reminderAnchors[kind, default: 0] += 1
    }

    public func updateAudio(_ status: AudioStatus, counters: AudioCounters) {
        audio = status
        audioCounters = counters
    }

    /// 可被审查的扁平诊断载荷。所有 value 要么是白名单枚举 rawValue，
    /// 要么是整数计数字符串——绝无输入内容派生的字符串。
    public func payload() -> [String: String] {
        var result: [String: String] = [
            "permission": permission.rawValue,
            "tapState": tap.state.rawValue,
            "tapCreateFailures": String(tap.tapCreateFailures),
            "tapDisabledByTimeout": String(tap.tapDisabledByTimeoutCount),
            "tapDisabledByUserInput": String(tap.tapDisabledByUserInputCount),
            "tapEventsObserved": String(tap.eventsObserved),
            "tapReenables": String(tap.reenables),
            "audioState": audio.stateRawValue,
            "audioReason": audio.reasonRawValue ?? "-",
            "audioStartAttempts": String(audioCounters.startAttempts),
            "audioStartFailures": String(audioCounters.startFailures),
            "audioConfigChanges": String(audioCounters.configChanges),
            "audioPreviewDropped": String(audioCounters.previewDropped),
        ]
        result["caretLastUsed"] = caret.lastUsed.rawValue
        result["caretNilRects"] = String(caret.nilRectCount)
        result["caretElectronActivations"] = String(caret.electronActivations)
        result["caretElectronWebAreaSeen"] = String(caret.electronWebAreaSeen)
        result["caretElectronTreePopulated"] = String(caret.electronTreePopulated)
        result["markerSymbolsAvailable"] = caret.markerSymbolsAvailable ? "1" : "0"
        // v0.7 浏览器专项：只写枚举 rawValue 与计数矩阵，绝不写 bundle id / 坐标 / 文本。
        result["browserFamily"] = caret.browserFamily.rawValue
        result["browserTreeWakeAttempts"] = String(caret.browserTreeWakeAttempts)
        result["browserTreePopulated"] = String(caret.browserTreePopulated)
        result["browserWebAreaSeen"] = String(caret.browserWebAreaSeen)
        for family in BrowserFamily.allCases {
            for tier in CaretPrecisionTier.allCases {
                result["caretPrecision.\(family.rawValue).\(tier.rawValue)"] =
                    String(caret.precisionByFamily[family]?[tier] ?? 0)
            }
        }
        for route in FocusRoute.allCases {
            result["caret.focusRoute.\(route.rawValue)"] = String(caret.focusRoutes[route] ?? 0)
        }
        for plan in MarkerPlan.allCases {
            result["caret.markerPlan.\(plan.rawValue)"] = String(caret.markerPlans[plan] ?? 0)
        }
        for source in CaretSource.allCases {
            result["caret.\(source.rawValue)"] = String(caretSources[source] ?? 0)
            result["caretAttempts.\(source.rawValue)"] = String(caret.attempts[source] ?? 0)
        }
        for reason in CaretFailureReason.allCases {
            result["caretFailure.\(reason.rawValue)"] = String(caret.failures[reason] ?? 0)
        }
        for kind in ReminderAnchorKind.allCases {
            result["reminderAnchor.\(kind.rawValue)"] = String(reminderAnchors[kind] ?? 0)
        }
        return result
    }

    /// 供“复制诊断信息”按钮使用；稳定排序、纯状态与计数。
    public func summary() -> String {
        payload()
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n")
    }
}
