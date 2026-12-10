import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// 焦点解析路由（纯枚举，供真机诊断判断哪条来源命中；无坐标 / 无文本）。
/// rawValue 即写进诊断计数的 key 名。
public enum FocusRoute: String, Codable, CaseIterable, Equatable, Sendable {
    case axFocus = "axFocus"     // R0 系统级 kAXFocusedApplicationAttribute 取入口 pid（不改定位路径）
    case appFocus = "appFocus"   // R1 应用级 kAXFocusedUIElement（钉钉命中）
    case nearFocus = "nearFocus" // R2 焦点附近 BFS 找可编辑候选（微信主路径）
    case hitTest = "hitTest"     // R5 鼠标位置 hit-test / 祖先链兜底
    case mouseOnly = "mouseOnly" // 彻底拿不到元素，只剩鼠标
    case none
}

/// 候选元素的“能力快照”：只含角色、属性名集合、几何。
/// 绝不读任何属性【值】，尤其不读文字内容——只看属性【名】是否存在。
public struct FocusCapabilitySnapshot: Equatable, Sendable {
    public let role: String
    public let attributeNames: Set<String>
    public let frame: CGRect?

    public init(role: String, attributeNames: Set<String>, frame: CGRect?) {
        self.role = role
        self.attributeNames = attributeNames
        self.frame = frame
    }
}

/// 能力评分结果（值类型，纯元数据）。
public struct FocusCapabilityScore: Equatable, Sendable {
    public let supported: Bool
    public let score: Int
    public let isSecure: Bool

    public init(supported: Bool, score: Int, isSecure: Bool) {
        self.supported = supported
        self.score = score
        self.isSecure = isSecure
    }
}

/// Cotabby FocusCapabilityResolver 的隐私裁剪版：
/// 四项能力全部改判“属性名是否存在”，不读值、不读两侧文本。
public enum FocusCapabilityResolver {
    /// 可编辑角色白名单（只读 role 字符串，属枚举非内容）。
    public static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSecureTextField", "AXComboBox",
    ]
    /// 选区能力二选一即为必需。
    static let selectionAttributes: Set<String> = [
        "AXSelectedTextRange", "AXSelectedTextMarkerRange",
    ]

    public static func isSecure(role: String) -> Bool {
        role == "AXSecureTextField"
    }

    /// 纯函数：能力打分。
    /// - 必需：role 可编辑 且 选区属性名二选一存在；否则 unsupported（不强上）。
    /// - 加分：有几何（AXPosition+AXSize）、marker 能力（微信路径）、textValue 属性名。
    public static func score(snapshot: FocusCapabilitySnapshot) -> FocusCapabilityScore {
        guard editableRoles.contains(snapshot.role),
              !snapshot.attributeNames.isDisjoint(with: selectionAttributes) else {
            return FocusCapabilityScore(supported: false, score: 0, isSecure: false)
        }
        var value = 10
        if snapshot.frame != nil { value += 4 }
        if snapshot.attributeNames.contains("AXSelectedTextMarkerRange") { value += 3 }
        // textValue 能力只看属性【名】存在性，绝不取值。
        if snapshot.attributeNames.contains("AXValue") { value += 1 }
        return FocusCapabilityScore(
            supported: true,
            score: value,
            isSecure: isSecure(role: snapshot.role)
        )
    }
}

/// 候选包装：把能力快照与任意载荷绑定，便于纯函数单测（测试载荷用 String，生产用 AXUIElement）。
public struct FocusCandidate<T>: Equatable where T: Equatable {
    public let snapshot: FocusCapabilitySnapshot
    public let value: T

    public init(snapshot: FocusCapabilitySnapshot, value: T) {
        self.snapshot = snapshot
        self.value = value
    }
}

/// 候选择优纯函数：截断 → 过滤不可支持 → 先比能力分、同分比离鼠标距离。
public enum FocusCandidateSelector {
    /// 有界遍历上限，防卡顿。
    public static let defaultMaxNodes = 120

    public static func pick<T: Equatable>(
        candidates: [FocusCandidate<T>],
        mouse: CGPoint,
        maxNodes: Int = defaultMaxNodes
    ) -> FocusCandidate<T>? {
        var best: FocusCandidate<T>?
        var bestScore = -1
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for candidate in candidates.prefix(max(0, maxNodes)) {
            let verdict = FocusCapabilityResolver.score(snapshot: candidate.snapshot)
            guard verdict.supported else { continue }
            let distance = candidate.snapshot.frame.map {
                hypot($0.midX - mouse.x, $0.midY - mouse.y)
            } ?? CGFloat.greatestFiniteMagnitude
            if verdict.score > bestScore ||
                (verdict.score == bestScore && distance < bestDistance) {
                best = candidate
                bestScore = verdict.score
                bestDistance = distance
            }
        }
        return best
    }
}

/// 有界 BFS 预算（纯值类型）。浏览器族放宽到 8 层 / 200 节点；时间预算仍由调用方
/// roundBudget（0.20s）截断，放宽节点数不牺牲延迟。
public struct FocusBFSBudget: Equatable, Sendable {
    public let maxDepth: Int
    public let maxNodes: Int

    public init(maxDepth: Int, maxNodes: Int) {
        self.maxDepth = max(0, maxDepth)
        self.maxNodes = max(0, maxNodes)
    }

    /// 非浏览器：保持 v0.7 原有预算。
    public static let `default` = FocusBFSBudget(maxDepth: 6, maxNodes: 120)
    /// 浏览器族：Chromium 部分树更深，放宽层数与节点数。
    public static let browser = FocusBFSBudget(maxDepth: 8, maxNodes: 200)

    /// 纯函数：仅由浏览器族枚举选预算，不读取任何元素内容。
    public static func forFamily(_ family: BrowserFamily) -> FocusBFSBudget {
        family == .none ? `default` : browser
    }
}

/// 有界 BFS 纯函数：把 kAXChildrenAttribute 与 kAXContentsAttribute 两路子节点合并展开，
/// 同一 visited / deadline 预算内按节点身份去重；maxDepth、maxNodes、deadline 任一触顶
/// 即停止展开。生产传 AXUIElement，单测传 FakeNode，便于验证 AXContents 命中与超时停展。
public enum FocusEditableBFS {
    public static func best<Node: Equatable>(
        root: Node,
        childrenOf: (Node) -> [Node],
        contentsOf: (Node) -> [Node] = { _ in [] },
        snapshotOf: (Node) -> FocusCapabilitySnapshot,
        keyOf: (Node) -> ObjectIdentifier,
        mouse: CGPoint,
        budget: FocusBFSBudget,
        now: () -> TimeInterval,
        deadline: TimeInterval
    ) -> FocusCandidate<Node>? {
        var level: [Node] = [root]
        var visited: Set<ObjectIdentifier> = []
        var best: FocusCandidate<Node>?
        var bestScore = -1
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for _ in 0..<budget.maxDepth {
            guard !level.isEmpty, visited.count < budget.maxNodes,
                  now() < deadline else { break }
            var next: [Node] = []
            for node in level {
                guard visited.count < budget.maxNodes, now() < deadline else { break }
                // children 与 contents 可能指向同一节点：同一预算内只访问一次。
                guard visited.insert(keyOf(node)).inserted else { continue }
                let snap = snapshotOf(node)
                let verdict = FocusCapabilityResolver.score(snapshot: snap)
                if verdict.supported {
                    let distance = snap.frame.map {
                        hypot($0.midX - mouse.x, $0.midY - mouse.y)
                    } ?? CGFloat.greatestFiniteMagnitude
                    if verdict.score > bestScore ||
                        (verdict.score == bestScore && distance < bestDistance) {
                        best = FocusCandidate(snapshot: snap, value: node)
                        bestScore = verdict.score
                        bestDistance = distance
                    }
                }
                next.append(contentsOf: childrenOf(node))
                next.append(contentsOf: contentsOf(node))
            }
            level = next
        }
        return best
    }
}

/// marker 策略（诊断枚举）。
public enum MarkerPlan: String, Codable, CaseIterable, Equatable, Sendable {
    case direct = "direct"      // 直传 AXSelectedTextMarkerRange → bounds（微信已验证）
    case collapse = "collapse"  // dlsym 折叠到起点再取 bounds（运行时兜底）
    case skip = "skip"          // 没有 markerRange，跳过
}

/// 纯函数：给定 markerRange 属性是否存在、dlsym 符号是否可用，决定主策略。
/// 关键回归：符号取不到时，只要 markerRange 在，仍走 direct（v0.3 曾因等符号而静默死）。
public enum MarkerPlanResolver {
    public static func markerPlan(markerRangeAvailable: Bool, symbolsAvailable: Bool) -> MarkerPlan {
        guard markerRangeAvailable else { return .skip }
        return .direct
    }
}

/// 一次焦点解析的结果。
public struct FocusResolution {
    public let element: AXUIElement
    public let route: FocusRoute
    public let isSecure: Bool
    /// 仅 hitTest 路由有值：元素 frame 推出的几何兜底（precision 全失败时用）。
    public let hitTestFallbackRect: CGRect?

    public init(
        element: AXUIElement,
        route: FocusRoute,
        isSecure: Bool,
        hitTestFallbackRect: CGRect? = nil
    ) {
        self.element = element
        self.route = route
        self.isSecure = isSecure
        self.hitTestFallbackRect = hitTestFallbackRect
    }
}

/// 在六层 CaretProbe 之前插入的“焦点元素解析器”。
/// R1 应用级焦点 → R2 焦点附近 BFS 可编辑候选 → R5 鼠标 hit-test / 祖先链。
/// 只枚举角色、属性名与几何，绝不读取输入文字内容。
public enum FocusElementResolver {
    /// 有界 BFS 参数（非浏览器默认值；浏览器族由 forFamily 放宽）。
    public static let maxDepth = FocusBFSBudget.default.maxDepth
    public static let maxNodes = FocusBFSBudget.default.maxNodes

    /// 主入口：拿到一个可用的可编辑元素。返回 nil 表示只剩鼠标兜底。
    /// family 决定 BFS 预算；onRoute 回调用于记诊断计数（同步、每次成功定位恰好一次）。
    public static func resolve(
        app: AXUIElement,
        context: CaretRequestContext,
        deadline: TimeInterval,
        family: BrowserFamily = .none,
        onRoute: (FocusRoute) -> Void
    ) -> FocusResolution? {
        let budget = FocusBFSBudget.forFamily(family)
        // R1：现有应用级 kAXFocusedUIElement（钉钉命中），保留原语义不强加能力打分。
        if let focused = focusedElement(of: app) {
            onRoute(.appFocus)
            return FocusResolution(
                element: focused,
                route: .appFocus,
                isSecure: AGax.isSecure(focused)
            )
        }

        let axMouse = axMousePoint(context: context)

        // R2：起点优先鼠标 hit-test 元素，其次 app 的 AXWindow；有界 BFS + 能力打分。
        var roots: [AXUIElement] = []
        if let hit = hitTestElement(appKitMouse: context.mouse) { roots.append(hit) }
        roots.append(contentsOf: windowRoots(of: app))
        for root in roots {
            if let best = searchEditable(
                near: root, axMouse: axMouse, deadline: deadline, budget: budget
            ) {
                onRoute(.nearFocus)
                return FocusResolution(
                    element: best.value,
                    route: .nearFocus,
                    isSecure: bestScoreIsSecure(best.snapshot)
                )
            }
        }

        // R5：hit-test 命中元素的祖先链里找可编辑元素；几何兜底由元素 frame 推出。
        if let hit = hitTestElement(appKitMouse: context.mouse),
           let editable = editableAncestor(of: hit, deadline: deadline) {
            let rect = AGax.frame(editable).map {
                TrailGeometry.axRectFromHitTestElement(
                    frame: $0,
                    screen: TrailGeometry.screenFrame(
                        containingAppKit: context.mouse,
                        screens: context.screens,
                        fallback: context.fallbackScreen
                    )
                )
            }
            onRoute(.hitTest)
            return FocusResolution(
                element: editable,
                route: .hitTest,
                isSecure: AGax.isSecure(editable),
                hitTestFallbackRect: rect
            )
        }

        return nil
    }

    // MARK: - 内部（只读 AX 辅助）

    /// R1：应用级焦点元素。
    private static func focusedElement(of app: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            app, kAXFocusedUIElementAttribute as CFString, &value
        ) == .success, let value else { return nil }
        let element = value as! AXUIElement
        return element
    }

    /// 系统级 hit-test：AppKit 鼠标坐标（左下原点）直接传，取命中元素。
    private static func hitTestElement(appKitMouse mouse: CGPoint) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        var hit: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(
            system, Float(mouse.x), Float(mouse.y), &hit
        )
        guard status == .success else { return nil }
        return hit
    }

    /// app 的 AXWindow 列表（最多取前几个作为 BFS 根）。
    private static func windowRoots(of app: AXUIElement) -> [AXUIElement] {
        guard let windows = AGax.attribute(kAXWindowsAttribute, from: app) as? [AXUIElement] else {
            return []
        }
        return Array(windows.prefix(4))
    }

    /// 只枚举属性【名】，不取值。
    private static func attributeNames(of element: AXUIElement) -> Set<String> {
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(element, &names) == .success, let names else {
            return []
        }
        return Set((names as? [String]) ?? [])
    }

    private static func snapshot(of element: AXUIElement) -> FocusCapabilitySnapshot {
        AGax.setTimeout(element)
        return FocusCapabilitySnapshot(
            role: AGax.role(element) ?? "",
            attributeNames: attributeNames(of: element),
            frame: AGax.frame(element)
        )
    }

    private static func bestScoreIsSecure(_ snapshot: FocusCapabilitySnapshot) -> Bool {
        FocusCapabilityResolver.isSecure(role: snapshot.role)
    }

    /// 有界 BFS：kAXChildrenAttribute + kAXContentsAttribute 两路展开，同一预算内去重。
    private static func searchEditable(
        near root: AXUIElement,
        axMouse: CGPoint,
        deadline: TimeInterval,
        budget: FocusBFSBudget
    ) -> FocusCandidate<AXUIElement>? {
        FocusEditableBFS.best(
            root: root,
            childrenOf: { axChildren(of: $0) },
            contentsOf: { axContents(of: $0) },
            snapshotOf: { snapshot(of: $0) },
            keyOf: { ObjectIdentifier($0) },
            mouse: axMouse,
            budget: budget,
            now: { Date.timeIntervalSinceReferenceDate },
            deadline: deadline
        )
    }

    /// 只读 kAXChildrenAttribute 的子节点（元素引用，非文字）。
    private static func axChildren(of element: AXUIElement) -> [AXUIElement] {
        AGax.attribute(kAXChildrenAttribute, from: element) as? [AXUIElement] ?? []
    }

    /// Chromium 部分树用 kAXContentsAttribute 暴露可编辑节点；只读元素引用。
    private static func axContents(of element: AXUIElement) -> [AXUIElement] {
        AGax.attribute(kAXContentsAttribute, from: element) as? [AXUIElement] ?? []
    }

    /// 从 hit-test 元素沿 parent 链向上找可编辑元素（最多 6 层）。
    private static func editableAncestor(
        of element: AXUIElement,
        deadline: TimeInterval
    ) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<6 {
            guard let node = current,
                  Date.timeIntervalSinceReferenceDate < deadline else { break }
            let verdict = FocusCapabilityResolver.score(snapshot: snapshot(of: node))
            if verdict.supported { return node }
            current = AGax.parent(node)
        }
        return nil
    }

    /// AppKit 鼠标 → AX 坐标（左上原点），用于与 AX 元素 frame 比距离。
    private static func axMousePoint(context: CaretRequestContext) -> CGPoint {
        let screen = TrailGeometry.screenFrame(
            containingAppKit: context.mouse,
            screens: context.screens,
            fallback: context.fallbackScreen
        )
        return CGPoint(x: context.mouse.x, y: screen.maxY - context.mouse.y)
    }
}
