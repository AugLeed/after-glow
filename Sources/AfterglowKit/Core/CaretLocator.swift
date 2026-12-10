import AppKit
import ApplicationServices
import Darwin
import Foundation

/// 光标位置来源（纯元数据，供分层降级诊断计数）。
/// rawValue 即写入诊断计数的键名，真机按这些名字判断哪条路径生效。
public enum CaretSource: String, Codable, CaseIterable, Equatable, Sendable {
    case directCaret = "direct_caret"   // L2 AXSelectedTextRange + AXBoundsForRange
    case marker = "marker"              // L3 AXSelectedTextMarkerRange + AXBoundsForTextMarkerRange
    case textRect = "text_rect"         // L4 前一字符边界反推
    case frame = "frame"                // L5 焦点文本元素 / 祖先 frame 底边
    case mouse = "mouse"                // L6 兜底鼠标
    case none
}

/// 失败原因（枚举，无内容），只进内存态计数。
public enum CaretFailureReason: String, Codable, CaseIterable, Equatable, Sendable {
    case noFocus
    case noPermission
    case noAnswer
    case zeroSize
    case timeout
    case noWindow
    case staleFocus
}

/// v0.7 浏览器族：bundle id 只用于分类，不作为诊断载荷（红线：不读文字，也不外发 bundle id）。
public enum BrowserFamily: String, Codable, CaseIterable, Equatable, Sendable {
    case none
    case chromium
    case webkit
    case gecko
}

public enum BrowserSupport {
    /// 大小写不敏感 contains 匹配；微信/未知返回 none。
    public static func family(bundleIdentifier: String?) -> BrowserFamily {
        guard let id = bundleIdentifier?.lowercased() else { return .none }
        if ["chrome", "chromium", "edge", "brave", "electron", "hifox"]
            .contains(where: { id.contains($0) }) { return .chromium }
        if id.contains("safari") { return .webkit }
        if id.contains("firefox") { return .gecko }
        return .none
    }
}

/// v0.7 网页光标精度档：写入诊断计数，真机一读便知哪档生效（诚实标注，不假装支持）。
public enum CaretPrecisionTier: String, Codable, CaseIterable, Equatable, Sendable {
    case precise
    case anchor
    case mouse
    case none

    /// 由实际命中的来源归档：选区几何为 precise，输入框 frame 为 anchor，鼠标兜底为 mouse。
    public static func tier(for source: CaretSource) -> CaretPrecisionTier {
        switch source {
        case .directCaret, .marker, .textRect: return .precise
        case .frame: return .anchor
        case .mouse: return .mouse
        case .none: return .none
        }
    }
}

/// 坐标系门控：Chromium/Electron 的 AXBounds 返回窗口局部坐标需翻到全局；
/// Safari(WebKit) 原生树已是全局坐标，不得再翻。
public enum CaretCoordinateGate {
    public static func needsWindowLocalConversion(isElectron: Bool, family: BrowserFamily) -> Bool {
        isElectron || family == .chromium
    }
}

public struct CaretInfo {
    /// 全局 AX 坐标系（左上原点）下的矩形，nil 表示拿不到可用几何。
    public let rect: CGRect?
    public let bundleIdentifier: String?
    public let role: String?
    public let isSecure: Bool
    public let source: CaretSource

    public init(
        rect: CGRect?,
        bundleIdentifier: String?,
        role: String?,
        isSecure: Bool,
        source: CaretSource
    ) {
        self.rect = rect
        self.bundleIdentifier = bundleIdentifier
        self.role = role
        self.isSecure = isSecure
        self.source = source
    }
}

/// 分层降级的内存态计数：只有枚举与计数，不含坐标 / 内容，重启即清零。
public struct CaretDiagnostics: Equatable {
    public var attempts: [CaretSource: Int] = [:]
    public var successes: [CaretSource: Int] = [:]
    public var failures: [CaretFailureReason: Int] = [:]
    public var nilRectCount: Int = 0
    public var lastUsed: CaretSource = .none
    /// 焦点解析路由计数（appFocus/nearFocus/hitTest/mouseOnly/none）。
    public var focusRoutes: [FocusRoute: Int] = [:]
    /// marker 子策略计数（direct/collapse/skip）——区分“入口未命中”与“符号缺失”。
    public var markerPlans: [MarkerPlan: Int] = [:]
    /// dlsym collapse 符号是否可用（0/1），与 markerRange 是否存在分开判定。
    public var markerSymbolsAvailable: Bool = false
    /// Electron/Chromium 无障碍树激活次数（每个 pid 一次）。
    public var electronActivations: Int = 0
    /// 激活后 AX 树出现 AXWebArea 的次数（判断 AXManualAccessibility 是否生效）。
    public var electronWebAreaSeen: Int = 0
    /// 延迟重读后 AX 树出现 AXWebArea 或可编辑节点的次数（含 HIFox 二次唤醒）。
    public var electronTreePopulated: Int = 0

    // v0.7 浏览器专项（只含枚举与计数，无 bundle id / 坐标 / 文本）。
    public var browserFamily: BrowserFamily = .none
    public var browserTreeWakeAttempts: Int = 0
    public var browserTreePopulated: Int = 0
    public var browserWebAreaSeen: Int = 0
    public var precisionByFamily: [BrowserFamily: [CaretPrecisionTier: Int]] = [:]

    public init() {}

    public mutating func reset() {
        self = CaretDiagnostics()
    }

    /// 每次 resolve 的返回点恰好调用一次；staleFocus 丢弃帧记 none。
    public mutating func recordPrecision(family: BrowserFamily, source: CaretSource) {
        let tier = CaretPrecisionTier.tier(for: source)
        precisionByFamily[family, default: [:]][tier, default: 0] += 1
    }
}

/// 可注入的候选层提供者，便于在没有真实 AX 环境时单测降级顺序。
public protocol CaretProviding {
    func candidates() -> [(source: CaretSource, resolve: () -> CGRect?)]
}

public enum CaretResolver {
    /// 纯函数：惰性逐层求值，取第一个可用 rect。
    public static func firstAvailable(
        from provider: CaretProviding,
        onAttempt: ((CaretSource) -> Void)? = nil
    ) -> (source: CaretSource, rect: CGRect)? {
        for candidate in provider.candidates() {
            onAttempt?(candidate.source)
            if let rect = candidate.resolve() {
                return (candidate.source, rect)
            }
        }
        return nil
    }
}

/// 主线程采集、后台 AX 队列使用的只读上下文。避免在后台线程访问 AppKit 全局状态。
public struct CaretRequestContext {
    public let pid: pid_t?
    public let mouse: CGPoint
    public let screens: [CGRect]
    public let fallbackScreen: CGRect
    public let bundleIdentifier: String?
    public let appURL: URL?
    public let isElectron: Bool
    public let browserFamily: BrowserFamily
    /// 焦点入口：仅当 pid 来自系统级 kAXFocusedApplicationAttribute 时为 .axFocus（诊断计数用）。
    public let focusEntry: FocusRoute?

    public init(
        pid: pid_t?,
        mouse: CGPoint,
        screens: [CGRect],
        fallbackScreen: CGRect,
        bundleIdentifier: String?,
        appURL: URL?,
        isElectron: Bool,
        browserFamily: BrowserFamily = .none,
        focusEntry: FocusRoute? = nil
    ) {
        self.pid = pid
        self.mouse = mouse
        self.screens = screens
        self.fallbackScreen = fallbackScreen
        self.bundleIdentifier = bundleIdentifier
        self.appURL = appURL
        self.isElectron = isElectron
        self.browserFamily = browserFamily
        self.focusEntry = focusEntry
    }
}

/// Electron/Chromium 检测：bundle 内 framework 存在为准，bundle-id 仅兜底白名单。
public enum ElectronSupport {
    /// 已知 Electron/Chromium 应用（大小写不敏感，前缀匹配）。
    /// 注意：微信不是 Electron（实测设 AXManualAccessibility 返回 -25205），已移除。
    public static let knownBundleIDSubstrings: [String] = [
        "hifox", "electron", "chromium",
    ]

    public static func isElectron(bundleIdentifier: String?, appURL: URL?) -> Bool {
        if let id = bundleIdentifier?.lowercased(),
           knownBundleIDSubstrings.contains(where: { id.contains($0) }) {
            return true
        }
        guard let appURL else { return false }
        let frameworks = appURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Frameworks", isDirectory: true)
        let fm = FileManager.default
        return ["Electron Framework.framework", "Chromium Embedded Framework.framework"]
            .contains { fm.fileExists(atPath: frameworks.appendingPathComponent($0).path) }
    }
}

// MARK: - AXTextMarker 弱链接桥
//
// `AXTextMarkerRangeCopyStartMarker` / `AXTextMarkerRangeCreate` 在 Swift 下的符号可见性
// 随 SDK 变化（HIServices 私有头）。按方案要求用 dlsym 运行时取符号，取不到就静默降级，
// 不在编译/link 期引入硬依赖。只操作 range/marker，不读任何文字内容。

private typealias AGCopyStartMarker = @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?
private typealias AGCreateMarkerRange = @convention(c) (CFAllocator?, CFTypeRef, CFTypeRef) -> Unmanaged<CFTypeRef>?

private enum AXTextMarkerBridge {
    static let copyStartMarker: AGCopyStartMarker? = loadCopyStart()
    static let createRange: AGCreateMarkerRange? = loadCreateRange()

    /// 符号可用性诊断位：直传路径不依赖它，collapse 兜底才需要。
    static var symbolsAvailable: Bool {
        copyStartMarker != nil && createRange != nil
    }

    private static func libraryHandle() -> UnsafeMutableRawPointer? {
        dlopen(
            "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices",
            RTLD_NOW
        ) ?? dlopen(nil, RTLD_NOW)
    }

    private static func symbol(_ name: String) -> UnsafeMutableRawPointer? {
        guard let handle = libraryHandle() else { return nil }
        return dlsym(handle, name)
    }

    private static func loadCopyStart() -> AGCopyStartMarker? {
        guard let ptr = symbol("AXTextMarkerRangeCopyStartMarker") else { return nil }
        return unsafeBitCast(ptr, to: AGCopyStartMarker.self)
    }

    private static func loadCreateRange() -> AGCreateMarkerRange? {
        guard let ptr = symbol("AXTextMarkerRangeCreate") else { return nil }
        return unsafeBitCast(ptr, to: AGCreateMarkerRange.self)
    }
}

// MARK: - AX 只读数值/枚举辅助

/// internal 供 FocusElementResolver 复用；全部只读属性名/几何/枚举，不读文字内容。
enum AGax {
    static func setTimeout(_ element: AXUIElement) {
        _ = AXUIElementSetMessagingTimeout(element, Float(CaretLocator.messageTimeout))
    }

    static func attribute(_ name: String, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    static func string(_ name: String, from element: AXUIElement) -> String? {
        attribute(name, from: element) as? String
    }

    static func role(_ element: AXUIElement) -> String? {
        string(kAXRoleAttribute, from: element)
    }

    static func parent(_ element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXParentAttribute as CFString, &value
        ) == .success, let value else { return nil }
        let parent = value as! AXUIElement
        return parent
    }

    static func point(_ value: CFTypeRef) -> CGPoint? {
        let ax = value as! AXValue
        guard AXValueGetType(ax) == .cgPoint else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(ax, .cgPoint, &point) else { return nil }
        return point
    }

    static func size(_ value: CFTypeRef) -> CGSize? {
        let ax = value as! AXValue
        guard AXValueGetType(ax) == .cgSize else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(ax, .cgSize, &size) else { return nil }
        return size
    }

    static func rect(_ value: CFTypeRef) -> CGRect? {
        let ax = value as! AXValue
        guard AXValueGetType(ax) == .cgRect else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(ax, .cgRect, &rect) else { return nil }
        return rect
    }

    static func cfRange(_ value: CFTypeRef) -> CFRange? {
        let ax = value as! AXValue
        guard AXValueGetType(ax) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(ax, .cfRange, &range) else { return nil }
        return range
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = attribute(kAXPositionAttribute, from: element),
              let sizeValue = attribute(kAXSizeAttribute, from: element),
              let origin = point(position), let dimensions = size(sizeValue),
              dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }

    /// AXBoundsForRange（参数化属性）。只取几何，不取文本内容。
    static func bounds(for range: CFRange, in element: AXUIElement) -> CGRect? {
        var mutable = range
        guard let axRange = AXValueCreate(.cfRange, &mutable) else { return nil }
        var value: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            axRange,
            &value
        )
        guard status == .success, let value else { return nil }
        return rect(value)
    }

    /// dlsym collapse 符号是否可用（诊断位）。
    static var markerSymbolsAvailable: Bool { AXTextMarkerBridge.symbolsAvailable }

    /// AXBoundsForTextMarkerRange 只取几何，不读文本内容。
    private static func boundsForTextMarkerRange(_ range: CFTypeRef, in element: AXUIElement) -> CGRect? {
        var value: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            "AXBoundsForTextMarkerRange" as CFString,
            range,
            &value
        )
        guard status == .success, let value else { return nil }
        return rect(value)
    }

    /// 用 dlsym 符号折叠到起点；符号取不到返回 nil（直传路径不依赖它）。
    private static func collapsedMarkerRange(_ markerRange: CFTypeRef) -> CFTypeRef? {
        guard let copyStart = AXTextMarkerBridge.copyStartMarker,
              let createRange = AXTextMarkerBridge.createRange,
              let startRef = copyStart(markerRange) else { return nil }
        // takeRetainedValue 把 +1 所有权交给 ARC，离开作用域自动释放。
        let start = startRef.takeRetainedValue()
        guard let collapsedRef = createRange(nil, start, start) else { return nil }
        return collapsedRef.takeRetainedValue()
    }

    /// text-marker 定位：直接把已折叠的 AXSelectedTextMarkerRange 传给
    /// AXBoundsForTextMarkerRange（Rime/Squirrel 在微信已验证），collapse 仅作兜底。
    /// onPlan 同步回报本轮采用的策略，供诊断区分“入口未命中”与“符号缺失”。
    static func markerBounds(in element: AXUIElement, onPlan: ((MarkerPlan) -> Void)? = nil) -> CGRect? {
        let markerRange = attribute("AXSelectedTextMarkerRange", from: element)
        let plan = MarkerPlanResolver.markerPlan(
            markerRangeAvailable: markerRange != nil,
            symbolsAvailable: AXTextMarkerBridge.symbolsAvailable
        )
        onPlan?(plan)
        guard let markerRange else { return nil }

        // 主路径：直传（不依赖 collapse 符号）。
        if let bounds = boundsForTextMarkerRange(markerRange, in: element) {
            return bounds
        }
        // 兜底：dlsym 折叠到起点。
        guard AXTextMarkerBridge.symbolsAvailable,
              let collapsed = collapsedMarkerRange(markerRange) else { return nil }
        onPlan?(.collapse)
        return boundsForTextMarkerRange(collapsed, in: element)
    }

    /// 判断密码框：只读角色/子角色/描述枚举，不读文本。
    static func isSecure(_ element: AXUIElement) -> Bool {
        if role(element) == "AXSecureTextField" { return true }
        if string(kAXSubroleAttribute, from: element) == kAXSecureTextFieldSubrole { return true }
        if let desc = string(kAXRoleDescriptionAttribute, from: element)?.lowercased(),
           desc.contains("password") || desc.contains("密码") || desc.contains("secure text") {
            return true
        }
        var current = element
        for _ in 0..<6 {
            guard let parent = parent(current) else { break }
            if role(parent) == "AXSecureTextField" { return true }
            if string(kAXSubroleAttribute, from: parent) == kAXSecureTextFieldSubrole { return true }
            if let desc = string(kAXRoleDescriptionAttribute, from: parent)?.lowercased(),
               desc.contains("password") || desc.contains("密码") || desc.contains("secure text") {
                return true
            }
            current = parent
        }
        return false
    }

    /// 沿 parent 链向上找到顶层 AX 窗口，取其全局 frame。
    static func hostWindowFrame(from element: AXUIElement) -> CGRect? {
        var current = element
        for _ in 0..<12 {
            if role(current) == kAXWindowRole { return frame(current) }
            guard let parent = parent(current) else { break }
            current = parent
        }
        return nil
    }

    /// AXWebArea 有界的广度搜索：每个 pid 激活后只走一次，最多若干节点。
    static func hasWebArea(in root: AXUIElement, budget: Int = 40) -> Bool {
        var stack: [AXUIElement] = [root]
        var visited = 0
        while let current = stack.popLast(), visited < budget {
            visited += 1
            if role(current) == "AXWebArea" { return true }
            if let children = attribute(kAXChildrenAttribute, from: current) as? [AXUIElement] {
                stack.append(contentsOf: children)
            }
        }
        return false
    }

    /// 延迟重读判据：AX 树出现 AXWebArea 或任一可编辑节点即算唤醒。有界遍历。
    static func hasWebAreaOrEditable(in root: AXUIElement, budget: Int = 40) -> Bool {
        var stack: [AXUIElement] = [root]
        var visited = 0
        while let current = stack.popLast(), visited < budget {
            visited += 1
            let nodeRole = role(current) ?? ""
            if nodeRole == "AXWebArea" || FocusCapabilityResolver.editableRoles.contains(nodeRole) {
                return true
            }
            if let children = attribute(kAXChildrenAttribute, from: current) as? [AXUIElement] {
                stack.append(contentsOf: children)
            }
        }
        return false
    }
}

// MARK: - 单次定位的候选层（只依赖只读上下文，运行在后台 AX 队列）

private final class CaretProbe: CaretProviding {
    let element: AXUIElement
    let context: CaretRequestContext
    let deadline: TimeInterval
    /// 本轮遇到的失败原因，仅枚举，由 CaretLocator 汇总进诊断计数。
    private(set) var failureReasons: [CaretFailureReason] = []
    /// 本轮 marker 层采用的策略（仅当 marker 候选被实际尝试时才有值）。
    private(set) var markerPlansUsed: [MarkerPlan] = []

    private func note(_ reason: CaretFailureReason) {
        failureReasons.append(reason)
    }

    private var hasTime: Bool {
        Date.timeIntervalSinceReferenceDate < deadline
    }

    init(element: AXUIElement, context: CaretRequestContext, deadline: TimeInterval) {
        self.element = element
        self.context = context
        self.deadline = deadline
    }

    /// Electron 的 AXBoundsForRange 返回窗口局部坐标，这里做局部→全局转换。
    private func convertIfNeeded(_ rect: CGRect?) -> CGRect? {
        guard let rect else { return nil }
        if rect.height <= 0 {
            note(.zeroSize)
            return nil
        }
        guard CaretCoordinateGate.needsWindowLocalConversion(
            isElectron: context.isElectron, family: context.browserFamily
        ) else { return rect }
        guard let window = AGax.hostWindowFrame(from: element) else {
            note(.noWindow)
            return rect
        }
        return TrailGeometry.caretGlobalRect(
            local: rect, windowFrame: window, screens: context.screens
        )
    }

    func candidates() -> [(source: CaretSource, resolve: () -> CGRect?)] {
        guard hasTime else { return [] }
        return [
            (.directCaret, { [self] in
                guard self.hasTime,
                      let value = AGax.attribute(kAXSelectedTextRangeAttribute, from: self.element),
                      let range = AGax.cfRange(value),
                      let bounds = AGax.bounds(for: range, in: self.element) else { return nil }
                return self.convertIfNeeded(bounds)
            }),
            (.marker, { [self] in
                guard self.hasTime,
                      let bounds = AGax.markerBounds(in: self.element, onPlan: { plan in
                          self.markerPlansUsed.append(plan)
                      }) else { return nil }
                return self.convertIfNeeded(bounds)
            }),
            (.textRect, { [self] in
                guard self.hasTime,
                      let value = AGax.attribute(kAXSelectedTextRangeAttribute, from: self.element),
                      let range = AGax.cfRange(value), range.location > 0 else { return nil }
                let previous = CFRange(location: range.location - 1, length: 1)
                guard let prior = AGax.bounds(for: previous, in: self.element) else { return nil }
                let edge = CGRect(
                    x: prior.maxX, y: prior.minY, width: 0, height: prior.height
                )
                return self.convertIfNeeded(edge)
            }),
            (.frame, { [self] in
                guard self.hasTime else { return nil }
                if let own = AGax.frame(self.element), own.height > 0 { return own }
                var current = self.element
                for _ in 0..<6 {
                    guard self.hasTime, let parent = AGax.parent(current) else { break }
                    if let candidate = AGax.frame(parent), candidate.height > 0 {
                        return candidate
                    }
                    current = parent
                }
                return nil
            }),
            (.mouse, { [self] in
                guard self.hasTime else { return nil }
                return TrailGeometry.axRectFromMouse(
                    self.context.mouse,
                    screen: TrailGeometry.screenFrame(
                        containingAppKit: self.context.mouse,
                        screens: self.context.screens,
                        fallback: self.context.fallbackScreen
                    ),
                    height: TrailGeometry.caretFallbackHeight
                )
            }),
        ]
    }
}

/// 分层降级定位光标。只读取角色/坐标等数值与枚举，绝不读取输入内容。
///
/// 流程：主线程采集上下文 → 后台 AX 队列按 L2→L6 逐层尝试（含 Electron 树激活与
/// 局部→全局转换）→ 回主线程复核前台 pid → 回调。诊断只含枚举与计数。
public final class CaretLocator {

    public static let messageTimeout: TimeInterval = 0.035
    public static let roundBudget: TimeInterval = 0.20

    public var onCaretSource: ((CaretSource) -> Void)?
    public var onCaretDiagnostics: ((CaretDiagnostics) -> Void)?
    public private(set) var diagnostics: CaretDiagnostics {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return cachedDiagnostics
        }
        set {
            stateLock.lock()
            cachedDiagnostics = newValue
            stateLock.unlock()
        }
    }

    private let axQueue = DispatchQueue(label: "com.afterglow.caret.ax", qos: .userInitiated)
    private let stateLock = NSLock()
    private var cachedDiagnostics = CaretDiagnostics()
    private var activatedPIDs: Set<pid_t> = []

    public init() {}

    /// 主线程焦点入口信息：pid 只来自元素引用与 AXUIElementGetPid。
    private struct FrontmostAppInfo {
        let pid: pid_t?
        let bundleIdentifier: String?
        let appURL: URL?
        let focusEntry: FocusRoute?
    }

    /// 焦点入口优先系统级 kAXFocusedApplicationAttribute 取 app/pid，失败回退
    /// NSWorkspace.frontmostApplication。只读元素引用与 pid，绝不读 system-wide focused 的 kAXValue。
    private static func frontmostAppInfo() -> FrontmostAppInfo {
        let system = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            system, kAXFocusedApplicationAttribute as CFString, &value
        ) == .success, let value {
            let element = value as! AXUIElement
            var pid: pid_t = 0
            if AXUIElementGetPid(element, &pid) == .success, pid > 0 {
                // bundle id / url 由 NSRunningApplication 按 pid 查，不从 AX 读字符串。
                let running = NSWorkspace.shared.runningApplications
                    .first { $0.processIdentifier == pid }
                return FrontmostAppInfo(
                    pid: pid,
                    bundleIdentifier: running?.bundleIdentifier,
                    appURL: running?.bundleURL,
                    focusEntry: .axFocus
                )
            }
        }
        let front = NSWorkspace.shared.frontmostApplication
        return FrontmostAppInfo(
            pid: front?.processIdentifier,
            bundleIdentifier: front?.bundleIdentifier,
            appURL: front?.bundleURL,
            focusEntry: nil
        )
    }

    /// 清零诊断（仅内存态）。与后台定位共享锁。
    public func resetDiagnostics() {
        diagnostics = CaretDiagnostics()
        publish(diagnostics)
    }

    /// 发起一次定位；结果和诊断均在回调中投递到主线程。
    public func locate(completion: @escaping (CaretInfo) -> Void) {
        let appInfo = Self.frontmostAppInfo()
        let screens = NSScreen.screens.map(\.frame)
        let fallback = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let context = CaretRequestContext(
            pid: appInfo.pid,
            mouse: NSEvent.mouseLocation,
            screens: screens,
            fallbackScreen: fallback,
            bundleIdentifier: appInfo.bundleIdentifier,
            appURL: appInfo.appURL,
            isElectron: ElectronSupport.isElectron(
                bundleIdentifier: appInfo.bundleIdentifier,
                appURL: appInfo.appURL
            ),
            browserFamily: BrowserSupport.family(bundleIdentifier: appInfo.bundleIdentifier),
            focusEntry: appInfo.focusEntry
        )

        axQueue.async { [weak self] in
            guard let self else { return }
            var info = self.resolve(context: context)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // 回主线程复核前台 app：已经切走则丢弃本帧过期坐标。
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != context.pid {
                    self.record(.staleFocus)
                    self.recordPrecision(.none, family: context.browserFamily)
                    info = CaretInfo(
                        rect: nil,
                        bundleIdentifier: info.bundleIdentifier,
                        role: info.role,
                        isSecure: info.isSecure,
                        source: .none
                    )
                    self.publish(self.diagnostics)
                }
                completion(info)
            }
        }
    }

    // MARK: - 后台解析

    private func resolve(context: CaretRequestContext) -> CaretInfo {
        var snapshot = diagnostics
        let start = Date.timeIntervalSinceReferenceDate
        snapshot.markerSymbolsAvailable = AGax.markerSymbolsAvailable
        snapshot.browserFamily = context.browserFamily
        // 焦点入口计数：系统级 kAXFocusedApplicationAttribute 命中（与定位路径计数并列）。
        if let entry = context.focusEntry {
            snapshot.focusRoutes[entry, default: 0] += 1
        }

        guard let pid = context.pid, pid > 0 else {
            snapshot.focusRoutes[.mouseOnly, default: 0] += 1
            snapshot.failures[.noFocus, default: 0] += 1
            snapshot.nilRectCount += 1
            let info = mouseFallback(context: context, secure: false)
            snapshot.successes[.mouse, default: 0] += 1
            snapshot.lastUsed = .mouse
            snapshot.recordPrecision(family: context.browserFamily, source: .mouse)
            diagnostics = snapshot
            publish(snapshot)
            return info
        }

        let app = AXUIElementCreateApplication(pid)
        AGax.setTimeout(app)
        // Electron 框架检测命中但 bundle id 未分类时按 chromium 唤醒（保持旧语义）。
        let wakeFamily: BrowserFamily = context.browserFamily != .none
            ? context.browserFamily : (context.isElectron ? .chromium : .none)
        if wakeFamily != .none {
            snapshot.browserTreeWakeAttempts += 1
            activateAXTree(app, pid: pid, family: wakeFamily, snapshot: &snapshot)
        }
        AGax.setTimeout(app)

        // 六层之前先拿可编辑元素：R1 appFocus → R2 nearFocus → R5 hitTest。
        // 不再因应用级 kAXFocusedUIElement 失败就整条退回鼠标（微信/HIFox 的 -25212 卡点）。
        guard let resolution = FocusElementResolver.resolve(
            app: app,
            context: context,
            deadline: start + Self.roundBudget,
            family: context.browserFamily,
            onRoute: { route in
                snapshot.focusRoutes[route, default: 0] += 1
            }
        ) else {
            snapshot.focusRoutes[.mouseOnly, default: 0] += 1
            snapshot.failures[.noFocus, default: 0] += 1
            snapshot.nilRectCount += 1
            let info = mouseFallback(context: context, secure: false)
            snapshot.successes[.mouse, default: 0] += 1
            snapshot.lastUsed = .mouse
            snapshot.recordPrecision(family: context.browserFamily, source: .mouse)
            diagnostics = snapshot
            publish(snapshot)
            return info
        }

        let element = resolution.element
        AGax.setTimeout(element)

        let role = AGax.role(element)
        let secure = resolution.isSecure

        let probe = CaretProbe(
            element: element,
            context: context,
            deadline: start + Self.roundBudget
        )
        let located = CaretResolver.firstAvailable(from: probe) { source in
            snapshot.attempts[source, default: 0] += 1
        }
        for reason in probe.failureReasons {
            snapshot.failures[reason, default: 0] += 1
        }
        for plan in probe.markerPlansUsed {
            snapshot.markerPlans[plan, default: 0] += 1
        }
        if let located {
            snapshot.successes[located.source, default: 0] += 1
            snapshot.lastUsed = located.source
        } else {
            // 精确层全失败：hitTest 路由有元素 frame 兜底，优于裸鼠标。
            if resolution.route == .hitTest, resolution.hitTestFallbackRect != nil {
                snapshot.successes[.frame, default: 0] += 1
                snapshot.lastUsed = .frame
            } else {
                snapshot.nilRectCount += 1
                snapshot.failures[
                    Date.timeIntervalSinceReferenceDate - start >= Self.roundBudget
                        ? .timeout : .noAnswer, default: 0
                ] += 1
            }
        }

        let info: CaretInfo
        if let located {
            info = CaretInfo(
                rect: located.rect,
                bundleIdentifier: context.bundleIdentifier,
                role: role,
                isSecure: secure,
                source: located.source
            )
        } else if resolution.route == .hitTest, let hitRect = resolution.hitTestFallbackRect {
            info = CaretInfo(
                rect: hitRect,
                bundleIdentifier: context.bundleIdentifier,
                role: role,
                isSecure: secure,
                source: .frame
            )
        } else {
            info = mouseFallback(context: context, secure: secure)
            snapshot.successes[.mouse, default: 0] += 1
            snapshot.lastUsed = .mouse
        }
        if Date.timeIntervalSinceReferenceDate - start >= Self.roundBudget {
            snapshot.failures[.timeout, default: 0] += 1
        }
        snapshot.recordPrecision(family: context.browserFamily, source: info.source)
        diagnostics = snapshot
        publish(snapshot)
        return info
    }

    /// 浏览器专项 AX 树唤醒（v0.7）：每个 pid 首次命中一次，读回值不可靠，
    /// 以 AX 树出现可编辑节点为准。Chromium 系（含 Electron）设公开属性并 0/80/160ms
    /// 重读；WebKit/Gecko 原生树只做 0ms 一次检测。旧 electron* 计数双写保持兼容。
    private func activateAXTree(
        _ app: AXUIElement,
        pid: pid_t,
        family: BrowserFamily,
        snapshot: inout CaretDiagnostics
    ) {
        let inserted = stateLock.lockWithResult { activatedPIDs.insert(pid).inserted }
        guard inserted else { return }
        snapshot.electronActivations += 1

        if family == .chromium {
            // Electron 官方公开属性，非 Apple 私有头；失败静默降级。
            _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }

        // Chromium 0/80/160ms 三次重读（累计 ≤160ms，落在 roundBudget 内）；
        // WebKit/Gecko 只做 0ms 一次检测，不引入等待。
        let checkpoints: [TimeInterval] = family == .chromium ? [0, 0.08, 0.16] : [0]
        for (index, at) in checkpoints.enumerated() {
            if index > 0 {
                Thread.sleep(forTimeInterval: at - checkpoints[index - 1])
            }
            if AGax.hasWebAreaOrEditable(in: app) {
                snapshot.electronTreePopulated += 1
                snapshot.browserTreePopulated += 1
                if AGax.hasWebArea(in: app) {
                    snapshot.electronWebAreaSeen += 1
                    snapshot.browserWebAreaSeen += 1
                }
                return
            }
        }
    }

    private func mouseFallback(context: CaretRequestContext, secure: Bool) -> CaretInfo {
        let screen = TrailGeometry.screenFrame(
            containingAppKit: context.mouse,
            screens: context.screens,
            fallback: context.fallbackScreen
        )
        return CaretInfo(
            rect: TrailGeometry.axRectFromMouse(
                context.mouse, screen: screen, height: TrailGeometry.caretFallbackHeight
            ),
            bundleIdentifier: context.bundleIdentifier,
            role: nil,
            isSecure: secure,
            source: .mouse
        )
    }

    // MARK: - 诊断投递（回调始终在主线程）

    private func record(_ reason: CaretFailureReason) {
        stateLock.lock()
        cachedDiagnostics.failures[reason, default: 0] += 1
        stateLock.unlock()
    }

    /// staleFocus 丢弃帧的精度归档（主线程，与 resolve 共享锁）。
    private func recordPrecision(_ source: CaretSource, family: BrowserFamily) {
        stateLock.lock()
        cachedDiagnostics.recordPrecision(family: family, source: source)
        stateLock.unlock()
    }

    private func publish(_ snapshot: CaretDiagnostics) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onCaretDiagnostics?(snapshot)
        }
    }
}

// MARK: - 小工具

private extension NSLock {
    func lockWithResult<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
