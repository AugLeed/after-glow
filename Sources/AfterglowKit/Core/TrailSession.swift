import CoreGraphics
import Foundation

/// 一段连续输入轨迹的生命周期事件（纯逻辑，不依赖 AX / AppKit）。
public enum TrailEvent: Equatable {
    case started
    case extended
    case restarted
}

/// 连续输入会话状态机。
///
/// `startPoint` / `endPoint` 是 AX 全局坐标下的轨迹锚点（已由 `TrailGeometry.anchor` 归一），
/// `lastRect` 保留原始 rect 仅用于同行判定。`lastKeyAt` 同时驱动 2s 过期与
/// 「提醒触发时是否在键入」的判定，与 60s 提醒抑制阈值互不混用。
public struct TrailSession {
    public private(set) var startPoint: CGPoint?
    public private(set) var endPoint: CGPoint?
    public private(set) var lastRect: CGRect?
    public private(set) var lastKeyAt: TimeInterval?
    public private(set) var lastSource: CaretSource = .none

    public init() {}

    /// v0.7：一段连续输入内终点沿输入方向（LTR，x 增大）单调推进。
    /// caret 回跳时保持上次最大 x，不缩回；y 仍随锚点，维持同行下划线语义。
    public static func monotonicEnd(current: CGPoint?, toward anchor: CGPoint) -> CGPoint {
        guard let current else { return anchor }
        return CGPoint(x: max(current.x, anchor.x), y: anchor.y)
    }

    /// 一次有效敲击喂入会话。
    ///
    /// - 首键或距上次键入 ≥ pause：以当前锚点重新起点（`.started`）。
    /// - 同一行：只推进头部（`.extended`）。
    /// - 换行 / 跨段落：以当前行起点重新起段，不跨段拉伸（`.restarted`）。
    @discardableResult
    public mutating func feed(
        rect: CGRect,
        source: CaretSource,
        now: TimeInterval,
        pause: TimeInterval,
        lineTolerance: CGFloat
    ) -> TrailEvent {
        let anchor = TrailGeometry.anchor(for: rect, source: source)

        let event: TrailEvent
        if let last = lastKeyAt, now - last < pause {
            if let previous = lastRect,
               abs(rect.minY - previous.minY) <= max(lineTolerance, previous.height * 0.6) {
                event = .extended
            } else {
                event = .restarted
            }
        } else {
            event = .started
        }

        if event == .extended {
            endPoint = Self.monotonicEnd(current: endPoint, toward: anchor)   // v0.7
        } else {
            startPoint = anchor
            endPoint = anchor
        }
        lastRect = rect
        lastKeyAt = now
        lastSource = source
        return event
    }

    /// 渲染循环每帧调用。超过 pause 无键入则清空会话，返回本次是否由活跃转为过期。
    /// 已过期时再次调用返回 false（幂等）。
    @discardableResult
    public mutating func expire(now: TimeInterval, pause: TimeInterval) -> Bool {
        guard let last = lastKeyAt, now - last >= pause else { return false }
        clear()
        return true
    }

    public mutating func clear() {
        startPoint = nil
        endPoint = nil
        lastRect = nil
        lastKeyAt = nil
        lastSource = .none
    }

    /// 是否处于「正在键入」窗口。恰好等于 pause 视为已过期（与 `feed` / `expire` 同口径）。
    public func isActive(at now: TimeInterval, pause: TimeInterval) -> Bool {
        guard let last = lastKeyAt else { return false }
        return now - last < pause
    }
}
