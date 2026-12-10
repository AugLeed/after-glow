# 余光 Afterglow v0.1.0 — 三个阻断级 Bug 技术方案与落地清单

> 负责人：清水（技术负责人）　执行人：周武泰　目标：Mac MVP 真机可用（用户 Mac + AirPods 2，ad-hoc 签名 v0.1.0）
>
> **隐私红线（一票否决，不可妥协）**：不记录、不上传、不持久化任何输入内容；诊断信息只允许出现「状态枚举 + 计数」，只在内存、不落盘、不联网、不含键码/时间戳/坐标/文本/Bundle ID。与 `docs/PRIVACY.md` §2 冲突时以 PRIVACY.md 为准。

---

## 0. 一页结论

三个 Bug 有同一个根因模式：**失败被静默吞掉 + 耗时操作压在主线程 + 隐私约束下缺少可观测性**。治理原则统一为四条：

1. **把"是否成功"变成显式状态机**：权限、tap、音频都要有可查询的 state，禁止用 `Bool` + `try?` 掩盖失败。
2. **失败只转成状态与计数**：所有"为什么没效果"都能在设置里看到，但看不到任何输入内容。
3. **耗时操作离开主线程**：音频初始化/重配置、设置持久化一律后台串行；主线程只做轻量派发。
4. **结构变更走模型层、延后一拍**：数组增删由模型方法在 main 的下一 run-loop turn 执行，视图只发意图。

| Bug | 一句话根因 | 方案主轴 | 验收核心 |
|---|---|---|---|
| 1 打字无效果 | 只查辅助功能、漏了输入监控；`tapCreate` 失败被 `_ =` 丢弃；caret 只有一条 AX 取法，拿不到就隐藏 | 双权限状态机 + tap 心跳诊断 + caret 四层降级 | 授权后任意输入框打字即出现余韵；失败时界面明确说明缺哪个权限 |
| 2 试听无声+彩虹圈 | `SoundEngine.init()` 在主线程同步 render + `try? engine.start()`；蓝牙切换无重配置 | 串行音频队列 + 状态机 + 配置变更重建 + 非阻塞 play | 点试听立即响应、<=200ms 出声；AirPods 切换后自动恢复，失败有提示 |
| 3 新增提醒闪退 | `ForEach($settings.reminders)` 迭代中同步 `append`/`removeAll`，SwiftUI 重入 | 模型层增删方法 + 结构变更延后一拍 + id 稳定标识 | 连点添加/删除 20+ 次不闪退，退出重启后配置仍在 |

---

## 1. Bug 1 — 授权后打字无效果

### 1.1 根因（证据）

- `Sources/Afterglow/main.swift:13`：只通过 `AfterglowCoordinator.isAccessibilityGranted`（→ `AXIsProcessTrusted()`）判断授权，**没有输入监控（Input Monitoring）**。
- `Sources/AfterglowKit/Core/KeyboardMonitor.swift:85-92`：`CGEvent.tapCreate(tap: .cghidEventTap, options: .listenOnly, ...)` 在 macOS 10.15+ 对非 root 进程还需要「输入监控」权限；未授权时返回 `nil`。`start()` 返回 `false`，但 `AfterglowCoordinator.swift:87` 写的是 `_ = keyboard.start()` —— 失败被彻底丢弃，界面仍显示"已监听"的错觉。
- `KeyboardMonitor.swift:103-108`：2 秒 watchdog 只会 `tapEnable` 已存在的 tap；回调 `callback` 忽略 `type` 参数（`.tapDisabledByTimeout` / `.tapDisabledByUserInput` 被静默吞掉），无法发现"tap 建了但收不到事件"。
- `AfterglowCoordinator.swift:114`：`guard !status.shouldHide, let rect = caret.rect` —— 只要 `rect == nil` 就 `panel.orderOut`。`CaretLocator.swift:50` 只尝试 `kAXSelectedTextRange` + `kAXBoundsForRange`，多数 App / 输入框不提供这两项 → 静默隐藏。这是"授权了也没效果"的**第二个独立根因**，且会被误判为权限问题。

### 1.2 权限申请与状态检测方案

实际需要**两项**系统能力，都只取元数据：

| 权限 | 用途 | 检测 API | 请求 / 引导 |
|---|---|---|---|
| 辅助功能 Accessibility | AX 取光标位置、安全输入框判定 | `AXIsProcessTrusted()`（已有） | `AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt: true])`（已有） |
| 输入监控 Input Monitoring | `.cghidEventTap` 全局键盘监听 | `CGPreflightListenEventAccess() -> Bool`（macOS 10.15+，Apple 文档化） | `CGRequestListenEventAccess() -> Bool`（系统弹窗，每安装一次）；用户未列入清单时打开深链接 `x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent` |

新增 `AfterglowKit/Core/Permissions/PermissionCoordinator.swift`（与 `docs/ARCHITECTURE.md` 的 `Permissions/` 边界一致）：

```swift
enum PermissionState: Equatable {
    case ready                 // 两项都有
    case needsAccessibility
    case needsInputMonitoring
    case waitingForRestart     // 用户刚在设置里改过，进程需重启才生效
    case denied                // 用户明确拒绝：优雅降级，不反复索取
}
```

- `refresh() -> PermissionState`：只做 `AXIsProcessTrusted()` + `CGPreflightListenEventAccess()` 查询 → 纯函数式，可单测。
- `requestInputMonitoring()`：先 `CGRequestListenEventAccess()`；返回 false 或用户未列入清单时，弹一个**带用途说明**的提示，再由用户主动点击打开深链接。不要在启动时不解释就索取。
- 可选增强：`IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)`（Apple DTS / WWDC19 提及，用于让 app 出现在输入监控清单）。属于未正式文档化的底层 API，若采用需 `#available(macOS 10.15, *)` 包裹并允许失败降级；**不作为必需依赖**，深链接始终可用。
- **TCC 变更需要重启进程才生效**：监听 `NSApplication.didBecomeActiveNotification`，回到前台时重新 `refresh()` 并尝试重建 tap；若 preflight 仍为 false 或重建后仍无事件，界面提示"请在系统设置中勾选余光，然后重启应用"。
- `AfterglowCoordinator.start()`（`:84-89`）改为：先 `refresh()`，非 `.ready` 时不 `keyboard.start()`、不假装运行中；状态变化通过回调驱动 `MenuBarController` 与设置页展示。
- 拒绝授权后不反复弹窗；只在菜单栏/设置页显示当前状态与手动引导入口。

### 1.3 tap 失效可观测方案（不记录内容）

扩展 `KeyboardMonitor`：

- `enum TapState: Equatable { case idle, starting, running, creationFailed, disabledBySystem, noEventsDetected, stopped }`
- `struct TapDiagnostics`：**仅计数与枚举**，全部值类型：`state`、`tapCreateFailures`、`tapDisabledByTimeoutCount`、`tapDisabledByUserInputCount`、`eventsObserved`、`reenables`、`lastRecoveryAt`（只记恢复时刻，不记单次击键时刻）。
- 回调检查 `type` 参数：出现 `.tapDisabledByTimeout` / `.tapDisabledByUserInput` 时计数 +1，并通过 `DispatchQueue.main.async` 重新 `tapEnable`（避免在回调内重入）。
- `start()` 返回 `StartResult`（`.started / .alreadyRunning / .failed(reason:)`），Coordinator 必须处理 `.failed` 并更新诊断状态——**删掉 `_ = keyboard.start()`**。
- **心跳判活**（关键）：watchdog 每 2 秒比较「本进程 `eventsObserved` 是否增长」与「系统 `CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)` 是否显示近期有按键」。系统有按键、我们没有 → 判定 `.noEventsDetected`，拆掉重建 tap（最多 3 次，0.5s/1s/2s 退避）；系统也空闲则不下结论，避免用户离开时误报。
- 抽出纯函数 `static func evaluateHealth(eventsDelta: Int, systemIdleSeconds: Double, tapEnabled: Bool) -> TapState?` 供单测，不依赖真实 tap。
- 诊断只进入内存中的设置页折叠区；**禁止** `os_log`/`print` 输出动态内容。复制诊断时只序列化枚举与计数。

### 1.4 caret 获取的分层降级与调试计数

`CaretInfo` 增加 `source: CaretSource`（`.selectedRangeBounds / .previousCharacterEdge / .visibleRangeBounds / .focusedElementFrame / .ancestorFrame / .none`）——仅表示"用了哪一层"，不含内容。

`CaretLocator.currentCaret()` 依次尝试，取第一个可用 rect 即返回；每层 AX 深度上限 **6**（与现有 `hasSecureAncestor` 一致，禁止遍历整棵 AX 树）：

1. `kAXSelectedTextRangeAttribute` → `kAXBoundsForRangeParameterizedAttribute`（现有 `CaretLocator.swift:49-65`），零宽时用前一字符右边缘。
2. `kAXVisibleCharacterRangeAttribute` → 同样走 `kAXBoundsForRange`（覆盖"不给选区但给可见区"的编辑器）。
3. 焦点元素几何：`kAXPositionAttribute` + `kAXSizeAttribute`（个别元素用 `kAXFrameAttribute`），取元素下沿作为锚点。
4. 父链（≤6 层）中第一个有 position/size 的祖先，取其下沿。
5. 都失败 → `.none`，Coordinator 维持隐藏。**宁可不显示，也不猜位置遮字**（铁律 2）。

安全判定必须在**实际使用的元素链**上重新计算：扩展 `hasSecureAncestor` 覆盖 `kAXSecureTextFieldSubrole` 与第 3/4 层走过的祖先，避免降级后误在密码框显示。

隐私守卫：所有 AXValue 只按 `.cfRange` / `.cgRect` / `.cgPoint` / `.cgSize` 数值类型读取，`bounds(for:)` 与 `cfRange(from:)` 已有 `AXValueGetType` 校验，新增 position/size helper 沿用；**绝不调用 `kAXValueAttribute` 取字符串**（`scripts/privacy_audit.sh` 已列为禁用项）。

调试计数：`struct CaretDiagnostics { attempts: [CaretSource: Int], successes: [CaretSource: Int], nilRectCount: Int, lastUsed: CaretSource }`，内存态、随启动重置、可在设置页诊断区查看/清零。抽出可注入 `CaretProviding` 协议的选层纯函数，使降级顺序能在无真实 AX 下单测。

---

## 2. Bug 2 — 声音试听无声 + 鼠标彩虹转圈

### 2.1 根因（证据）

- `SoundEngine.swift:153-161` 的 `init()` 在主线程同步执行：`renderBuffer` 6 段（纯计算但占主线程）、`try? engine.start()`、`player.play()`。`AfterglowCoordinator` 在 `applicationDidFinishLaunching` 中 lazy 初始化，因此这些全在 main 上。
- `engine.start()` 在 AirPods 2 等蓝牙设备切换/重配置时会阻塞主线程并可能失败；`try?` 吞掉错误 → 无声且无提示。主线程阻塞 → 彩虹圈。
- 没有监听 `AVAudioEngineConfigurationChange`，设备切换后引擎停留在坏状态。
- `setVolume`/`setMuted`（`:168-180`）从 main 直接改 `player.volume`，与音频引擎操作不在同一所有权域；`play` 的 `lastPlayed` 去重状态同样分散。

### 2.2 方案

**单一所有权**：新增串行队列 `com.afterglow.audio`（qos `.userInitiated`），引擎、player、graph、去重状态全部由它独占；主线程永不调用 `start/stop/attach/connect`。

状态机：
```swift
enum AudioState { case idle, preparing, ready, recovering, unavailable(AudioFailure) }
enum AudioFailure { case engineStartFailed, graphConnectFailed, noOutputDevice, configurationChange }
```
`onStateChange: (AudioState) -> Void` 在 main 上回调 → Coordinator → 设置页显示状态与「重试音频」按钮。

- **后台初始化**：`init()` 立即返回，仅 `queue.async { prepare() }`。`prepare()` 在音频队列上渲染 buffer（纯函数）、建 graph（显式单声道 44.1kHz 格式，让引擎重采样到设备）、`do/catch engine.start()`；成功置 `.ready` 并补播最多 1 个排队试听；失败置 `.unavailable(.engineStartFailed)` 并做**有界重试**（3 次：0.3s / 1s / 2s），不无限循环。删掉所有 `try?`。
- **设备变更重配置**：在音频队列注册 `AVAudioEngineConfigurationChange`，用 0.25s 可取消的 `DispatchWorkItem` 去抖。处理顺序：置 `.recovering` → `engine.stop()` → `engine.start()`；再失败则 `rebuildGraph()`（新建 engine + player，重新 attach/connect，杜绝"重复 attach"），应用已保存的音量/静音；仍失败 → `.unavailable(.configurationChange)`。
- **试听非阻塞**：`play(_:)` 只做 `queue.async { playOnAudioQueue(...) }`，去重也在音频队列。状态非 `.ready` 时最多暂存 1 个 `pendingSound`（后来覆盖先前），ready 后补播。`SettingsView.swift:112` 的试听按钮立即返回，彩虹圈消失。
- **可观测**：`AudioDiagnostics` 计数 `startAttempts / startFailures / configChanges / rebuilds / previewsDropped / pendingPlaybacks`，仅内存、进设置页诊断区；不记 OSStatus 数值到界面，不在日志输出动态内容。
- **线程安全**：`setVolume`/`setMuted` 在锁内存值，`queue.async` 应用到 `player.volume`；`lastPlayed` 归音频队列所有。
- **可测性**：抽出 `dedupe(lastPlayed:now:sound:minimumInterval:)` 纯函数与 `AudioEngineProviding` 协议（mock `start()` 抛错）单测状态迁移；现有 `SoundSynthesis` 确定性/幅度测试保持不变。

### 2.3 验收

- 点「试听」UI 无卡顿，AirPods 2 上 <=200ms 出声；快速连点不叠音。
- 断开/重连 AirPods、切换内置扬声器后，下一次敲击/试听自动恢复出声（无需重启 app）。
- 引擎失败时设置页显示明确状态与重试入口，不再是"无声 + 无解释"。
- `swift test` 全绿；`scripts/privacy_audit.sh` 通过。

---

## 3. Bug 3 — 新增提醒闪退

### 3.1 根因（证据）

`SettingsView.swift:143` 的 `ForEach($settings.reminders)` 生成的是**带索引的 binding**；「添加」按钮（`:182-187`）在 SwiftUI 同一次视图更新内同步 `settings.reminders.append(...)`，删除按钮（`:167`）同样在行内 `removeAll`。在 `ForEach` 迭代/差分期间改数组结构 → SwiftUI 重入崩溃。

### 3.2 方案（模型层 + 时序 + 线程）

1. **模型层唯一写路径**：在 `AppSettings` 增加 `addReminder(name:) -> ReminderTask?`（trim、非空校验、上限 12 条、创建默认任务）、`removeReminder(id:)`（按稳定 `id` 精确移除，替代行内 `removeAll`）、`updateReminder(id:changes:)`。视图不再直接改数组结构。
2. **时序契约**：结构变更（增/删）由按钮发意图，模型用 `DispatchQueue.main.async` 放到 **main 下一 run-loop turn** 执行，让 SwiftUI 先完成当前 update/diff。字段编辑（名称、开关、频度）仍用每行 binding 直接改——它们不改元素数量/身份，不触发重入。**该延迟只允许用于结构变更**。
3. **稳定身份**：把 `ForEach($settings.reminders)` 改为值式 `ForEach(settings.reminders, id: \.id)`，抽 `ReminderRow` 子视图，接收用 `Binding(get:set)` 按 `id` 查找得到的 `Binding<ReminderTask>`，或持有值 + 调 `updateReminder`。彻底移除索引型 binding，append 不再使已有行 binding 失效。`ReminderTask.id`（`UUID` / builtin id）作为身份保证。
4. **线程/持久化**：`AppSettings.persist()`（`:87-104`）目前在 main 同步写文件，输入名称时每次 `didSet` 都落盘。改为：在 main 构造 `SettingsSnapshot` 值拷贝 → 派发到专用串行队列，用 0.3s 可取消 `DispatchWorkItem` 去抖写入（与 `KeystrokeStore` 的队列模式一致）。消除主线程磁盘 I/O 与写风暴，且快照在入队前已复制，无竞态。
5. **测试**：临时目录构造 `AppSettings`，连续 add 5 次断言数量与 id 唯一；`removeReminder(id:)` 幂等且只删目标；空名被拒；字段编辑不影响元素身份；模拟 20 次快速增删的回归循环。真机 QA：设置页连点「添加」「删除」20+ 次。

### 3.3 验收

连点 20+ 次不闪退；列表数量与内容正确；退出重启后提醒配置仍在；Instruments 中打字时主线程无文件写入。

---

## 4. 给周武泰的落地清单（按依赖顺序）

| # | 文件 | 改动 | 依赖 | 验收要点 |
|---|---|---|---|---|
| 1 | `Sources/AfterglowKit/Core/AppSettings.swift` | 新增 `addReminder/removeReminder/updateReminder`；`persist()` 改后台串行 + 去抖 | 无 | 单测覆盖增删/幂等/持久化 |
| 2 | `Sources/AfterglowKit/UI/SettingsView.swift` | `reminderTab` 改值式 `ForEach(settings.reminders, id: \.id)` + `ReminderRow`；增删走模型方法并 `DispatchQueue.main.async` | #1 | 连点 20+ 次不崩 |
| 3 | `Sources/AfterglowKit/Core/Permissions/PermissionCoordinator.swift`（新增） | 双权限状态机、preflight/request、深链接、前台刷新 | 无 | 状态枚举单测；无新权限 |
| 4 | `Sources/Afterglow/main.swift`、`AfterglowCoordinator.swift:84-89` | 启动时按状态机引导；start 前校验；监听 `didBecomeActive`；删 `_ = keyboard.start()` | #3 | 缺任一权限时界面明确提示；拒绝后不骚扰 |
| 5 | `KeyboardMonitor.swift`（`:62-128`） | `TapState`/`TapDiagnostics`/回调 type 处理/心跳判活/`StartResult` | #3 | 拔权限、杀权限、假无事件场景可观测且不记录内容 |
| 6 | `CaretLocator.swift`（`:18-65`） | 四层降级 + `CaretSource` + 安全链重算 + `CaretDiagnostics` | 无 | 多 App/输入框命中率提升；密码框仍隐身 |
| 7 | `AfterglowCoordinator.swift:108-126` | 用 `CaretInfo.source` 与 rect；诊断接入 | #6 | 任意输入框出现余韵 |
| 8 | `SoundEngine.swift`（全文件重构） | 串行音频队列、状态机、后台 init、配置变更重建、非阻塞 play、计数 | 无 | 试听即时；AirPods 切换自动恢复 |
| 9 | `SettingsView.swift` 隐私 tab | 折叠「诊断」区（权限/tap/caret/audio 状态与计数）+ 复制/清零 | #5,#6,#8 | 复制文本不含任何内容字段 |
| 10 | `docs/PRIVACY.md` §3.2、`docs/ARCHITECTURE.md` | 明确输入监控为必需权限、诊断仅内存计数 | 全部 | 文档与实现一致，过审查 |
| 11 | `Tests/AfterglowKitTests/AfterglowKitTests.swift` | 各纯函数/模型/状态迁移单测 | #1,#3,#5,#6,#8 | `swift test` 全绿 |
| 12 | 真机验证（用户 Mac + AirPods 2） | 三 Bug 场景 + 权限拒绝/恢复 + 设备切换 | 全部 | 见各节验收 |

---

## 5. 全局验收标准（DoD）

- [ ] 三项 Bug 在 v0.1.0 同款 ad-hoc 包上真机复测通过。
- [ ] `SDKROOT=<Xcode macOS SDK> swift build -c release` 与 `swift test` 通过（README 的构建方式）。
- [ ] `scripts/privacy_audit.sh` 通过；新增代码未引入任何取字符/联网/上传 API。
- [ ] 诊断只含枚举与计数、内存态、可清零；复制文本经检查不含键码/时间戳/坐标/文本/Bundle ID。
- [ ] `docs/PRIVACY.md` 与 `docs/REVIEW_CHECKLIST.md` 逐条自查通过，尤其 §A（隐私）与 §B（权限最小化）。
- [ ] 未新增任何 entitlements / usage-description；无第三方依赖、无网络。

## 6. 风险与取舍

- **输入监控状态不可靠**：`CGPreflightListenEventAccess()` 是文档化路径，但 TCC 状态在进程生命周期内可能不刷新；以「preflight + tap 心跳」双证据判断，并提示重启，不假装 100% 准确。
- **caret 降级可能锚点偏差**：对奇异控件取元素/祖先下沿可能不完全贴合；按铁律 2「宁可弱一点/不显示，不遮字」，不猜到正文中间。
- **音频重建开销**：设备切换时重建 engine 略重，但切换低频且有去抖，可接受。
- **延后一拍的增删**：用户感知不到（同一 run loop 之后），但字段名/开关不可走这条路，否则编辑丢失。
- **CI 现状**：`.github/workflows/ci.yml` 仍是 placeholder；本次交付以本地构建/测试 + 隐私审计为准，CI 接线作为独立后续项（非本任务范围）。

## 7. 非目标

Windows 版本、网络/遥测/账号、屏幕录制/麦克风等新权限、主题与视觉重设计、引入第三方库、读取或持久化任何输入内容。

---

## 8. v0.5 光标定位重构（微信 / HIFox）

**根因**：卡点不在六层内部，而在六层之前。`CaretLocator.resolve()` 直接读应用级
`kAXFocusedUIElement`，微信 / HIFox 返回 -25212 后立即退鼠标兜底，L2~L5 从未执行。
方向没错，入口顺序错了。

**结构**：在六层 `CaretProbe` 前插入 `FocusElementResolver`，路由顺序：

| 路由 | 做法 | 隐私边界 |
|---|---|---|
| R1 appFocus | 现有应用级 `kAXFocusedUIElement`（钉钉命中） | 角色 / 几何 |
| R2 nearFocus | 从鼠标 hit-test 元素、app AXWindow 出发有界 BFS（深度≤6、节点≤120、roundBudget 内），按能力打分择优 | 只读 `AXUIElementCopyAttributeNames` 属性名 + position/size，不读任何字符串值 |
| R3 electronWake | `AXManualAccessibility` 追加 `AXEnhancedUserInterface`，0/80/160ms 有界重读 | 只枚举角色 |
| R4 marker | 直接把 `AXSelectedTextMarkerRange` 传给 `AXBoundsForTextMarkerRange`，collapse 降兜底，符号可用性进诊断 | 只操作 range / marker / 几何 |
| R5 hitTest | 系统级 hit-test + 祖先链；拿不到才零宽鼠标 rect | 几何 |

能力打分是 Cotabby `FocusCapabilityResolver` 的隐私裁剪版：四项能力（textValue /
selectionRange / caretBounds / editableTarget）全部改判**属性名是否存在**，必需项是
“可编辑 role + 选区属性二选一”，有几何 / marker 能力加分。绝不读“两侧有界文本”。

**副产物修正**：`ElectronSupport` 移除 `wechat` 白名单，改以 Electron Framework 是否存在
为准——微信实测设 `AXManualAccessibility` 返回 -25205，按原生 AX 处理。

**诊断 key**（全为枚举 rawValue + 整数，内存态、可清零，无坐标 / 文本 / 键码）：
`caret.focusRoute.*`、`caret.markerPlan.*`、`markerSymbolsAvailable`、
`caretElectronTreePopulated`（连同既有 `caretElectronActivations` / `caretElectronWebAreaSeen`）。

**真机判定**：
- 钉钉：`focusRoute.appFocus > 0` 且 `caretLastUsed=direct_caret`。
- 微信：期望 `focusRoute.nearFocus > 0`、`caret.marker > 0`、`caretLastUsed=marker`；
  若 `caretLastUsed=mouse` 且 `markerSymbolsAvailable=0` 是符号问题，若 `nearFocus=0` 是枚举入口问题。
- HIFox：看 `caretElectronActivations` / `caretElectronTreePopulated`；树唤不醒则只剩鼠标兜底，
  需王林确认是否接受体验降级。

**明确排除**：输入法 / IMK、火山引擎文章常量、OCR、读取或上传任何输入文字内容。
