import AppKit
import AVFoundation
import CoreAudio
import Foundation

import AfterglowAudioBridge

public enum SoundID: String, Codable, CaseIterable, Identifiable {
    case dewdrop      // 露滴
    case paperwhisper // 纸语
    case woodtap      // 木叩
    case chime        // 风铃
    case bubble       // 气泡
    case starlight    // 星响

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .dewdrop: return "露滴"
        case .paperwhisper: return "纸语"
        case .woodtap: return "木叩"
        case .chime: return "风铃"
        case .bubble: return "气泡"
        case .starlight: return "星响"
        }
    }

    public var englishName: String {
        switch self {
        case .dewdrop: return "Dewdrop"
        case .paperwhisper: return "Paperwhisper"
        case .woodtap: return "Woodtap"
        case .chime: return "Chime"
        case .bubble: return "Bubble"
        case .starlight: return "Starlight"
        }
    }

    public var mood: String {
        switch self {
        case .dewdrop: return "清透水滴，短促轻亮"
        case .paperwhisper: return "纸张轻颤，极轻沙沙"
        case .woodtap: return "温润木质轻叩，钝而短"
        case .chime: return "极轻风铃单音"
        case .bubble: return "圆润小泡一闪即破"
        case .starlight: return "细碎星光，尾带回响"
        }
    }
}

/// 确定性伪噪声，便于测试复现；不是加密用途。
private struct SeededNoise {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float(Int64(bitPattern: state >> 1)) / Float(Int64.max) * 2 - 1
    }
}

/// 6 套音效的纯函数合成器：输入样本序号，输出 [-1, 1] 的采样值。
/// LCO-2 音效规格定稿后只需替换 `synthesize` 内的参数。
public enum SoundSynthesis {
    public static let sampleRate: Int = 44_100

    /// 渲染 buffer 与节点连接必须共用同一格式（单声道），否则声道数不匹配会抛 NSException。
    public static let renderFormat = AVAudioFormat(
        standardFormatWithSampleRate: Double(sampleRate), channels: 1
    )!

    public static func duration(for sound: SoundID) -> Double {
        switch sound {
        case .dewdrop: return 0.085
        case .paperwhisper: return 0.110
        case .woodtap: return 0.095
        case .chime: return 0.140
        case .bubble: return 0.080
        case .starlight: return 0.145
        }
    }

    /// t 单位为秒，返回已限制幅度的采样值。所有音效峰值约 0.25（默认低音量）。
    public static func sample(_ sound: SoundID, at t: Double, seed: UInt64 = 0x5EED) -> Float {
        let twoPi = 2.0 * Double.pi
        var noise = SeededNoise(seed: seed)

        let value: Double
        switch sound {
        case .dewdrop:
            // 清透水滴：短促上扬正弦 + 快速指数衰减
            let freq = 1100.0 + 1500.0 * (t / 0.085)
            value = sin(twoPi * freq * t) * exp(-t * 46.0) * 0.9

        case .paperwhisper:
            // 纸语：极轻带通噪声，起振快、收束快
            let envelope = min(1.0, t / 0.008) * exp(-t * 34.0)
            let raw = Double(noise.next())
            value = (raw - previousNoise(seed: seed, t: t)) * envelope * 0.55

        case .woodtap:
            // 木叩：钝而短的木质基音 + 一点点敲击噪声
            let body = sin(twoPi * 430.0 * t) * exp(-t * 32.0)
            let knock = Double(noise.next()) * exp(-t * 130.0)
            value = body * 0.85 + knock * 0.18

        case .chime:
            // 风铃：两个泛音错开衰减，尾音轻漾
            value = sin(twoPi * 880.0 * t) * exp(-t * 14.0)
                + 0.42 * sin(twoPi * 1320.0 * t) * exp(-t * 18.0)

        case .bubble:
            // 气泡：圆润上滑音 + 起始一点泡裂噪声
            let progress = min(1.0, t / 0.08)
            let freq = 320.0 + 980.0 * pow(progress, 1.5)
            let pop = Double(noise.next()) * exp(-t * 220.0)
            value = sin(twoPi * freq * t) * exp(-t * 26.0) * 0.85 + pop * 0.12

        case .starlight:
            // 星响：高频星簇 + 轻微闪烁包络，尾巴带一点回响
            let shimmer = 0.85 + 0.15 * sin(twoPi * 7.0 * t)
            let cluster = sin(twoPi * 2093.0 * t) * exp(-t * 20.0)
                + 0.55 * sin(twoPi * 3136.0 * t) * exp(-t * 26.0)
                + 0.30 * sin(twoPi * 4186.0 * t) * exp(-t * 34.0)
            value = cluster * shimmer * 0.75
        }

        return Float(max(-1.0, min(1.0, value))) * 0.25
    }

    /// 纸语用的一阶差分需要上一个采样；用最小可复现近似替代。
    private static func previousNoise(seed: UInt64, t: Double) -> Double {
        var n = SeededNoise(seed: seed ^ 0x1)
        _ = n.next()
        return Double(n.next()) * 0.6
    }

    public static func renderBuffer(for sound: SoundID) -> AVAudioPCMBuffer {
        let format = renderFormat
        let frameCount = AVAudioFrameCount(Double(sampleRate) * duration(for: sound))
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        guard let channel = buffer.floatChannelData?[0] else { return buffer }
        for i in 0..<Int(frameCount) {
            channel[i] = sample(sound, at: Double(i) / Double(sampleRate))
        }
        return buffer
    }
}

/// 失败原因（枚举，无内容）。
public enum AudioFailure: String, Codable, CaseIterable, Equatable, Sendable {
    case engineStartFailed
    case configurationChange
    case scheduleFailed
}

/// 音频状态机，取代 `try? engine.start()` 的静默失败。
public enum AudioStatus: Equatable, Sendable {
    case idle
    case preparing
    case ready
    case degraded(reason: AudioFailure)

    public var stateRawValue: String {
        switch self {
        case .idle: return "idle"
        case .preparing: return "preparing"
        case .ready: return "ready"
        case .degraded: return "degraded"
        }
    }

    public var reasonRawValue: String? {
        if case .degraded(let reason) = self { return reason.rawValue }
        return nil
    }
}

/// 引擎内部状态：调度准入只看这里，不再只看 `engine.isRunning`。
///
/// 真机崩溃的根因就是 `engine.isRunning == true` 但 `playerNode.isPlaying == false`
/// 时直接 scheduleBuffer，AVFAudio 内部抛 ObjC NSException 导致 SIGABRT。
public enum AudioEngineState: String, Equatable, Sendable {
    case stopped
    case preparing
    case playing
    case failed
}

/// 调度准入闸门（纯函数，可单测）：只有 playing 状态且引擎与节点同时运行才允许调度。
public enum AudioSchedulingGate {
    public static func canSchedule(
        state: AudioEngineState,
        engineRunning: Bool,
        nodePlaying: Bool
    ) -> Bool {
        state == .playing && engineRunning && nodePlaying
    }
}

/// 仅计数的可观测指标，不含任何内容 / 时间戳。
/// 去重判定纯函数，便于单测（实际状态仍在音频队列内）。
public enum AudioDedupe {
    public static func shouldPlay(
        lastPlayed: [SoundID: TimeInterval],
        now: TimeInterval,
        sound: SoundID,
        minimumInterval: TimeInterval
    ) -> Bool {
        guard let last = lastPlayed[sound] else { return true }
        return now - last >= minimumInterval
    }
}

public struct AudioCounters: Equatable, Sendable {
    public var startAttempts: Int = 0
    public var startFailures: Int = 0
    public var configChanges: Int = 0
    public var previewDropped: Int = 0
    public var scheduleExceptions: Int = 0
    public var scheduleRetries: Int = 0
    public init() {}
}

/// 试听连点抑制（纯函数，可单测）。
public enum AudioPreviewDebounce {
    public static func shouldAccept(lastAcceptedAt: TimeInterval?, now: TimeInterval, interval: TimeInterval) -> Bool {
        guard let last = lastAcceptedAt else { return true }
        return now - last >= interval
    }
}

/// 基于 AVAudioEngine 的实时播放。
///
/// 本轮修复（清水方案 v0.1.2）：
/// - 引擎内部状态机：只有 `.playing`（engine.isRunning && player.isPlaying 同时成立）才允许调度；
/// - 所有 schedule / start / play / stop 串行到同一条 audioQueue；
/// - 监听引擎配置变化、CoreAudio 默认输出设备变化、回前台与唤醒，变化即 invalidate + 重建；
/// - scheduleBuffer 经 ObjC @try/@catch 桥接（Swift do/catch 抓不住 NSException），
///   失败重建后重试一次，仍失败进 `.failed` 并回调 UI，绝不崩溃；
/// - 试听入口由 Coordinator 做 debounce，防连点叠加。
public final class SoundEngine {

    private let audioQueue = DispatchQueue(label: "com.afterglow.audio.io", qos: .userInitiated)
    private let stateLock = NSLock()

    private var status: AudioStatus = .idle
    private var engineState: AudioEngineState = .stopped
    private var counters = AudioCounters()
    private var storedStatusHandler: ((AudioStatus, AudioCounters) -> Void)?

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var buffers: [SoundID: AVAudioPCMBuffer] = [:]
    private var currentVolume: Double = 0.35
    private var currentMuted = false
    private var lastPlayed: [SoundID: TimeInterval] = [:]
    private var pendingPreview: SoundID?
    private var pendingRetry: (sound: SoundID, isPreview: Bool)?
    private var preparing = false
    private var startToken = 0
    private var configWorkItem: DispatchWorkItem?

    private var configObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var deviceAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?

    public init() {
        // 纯函数合成放后台，主线程零阻塞。
        audioQueue.async { [weak self] in
            guard let self else { return }
            var rendered: [SoundID: AVAudioPCMBuffer] = [:]
            for sound in SoundID.allCases {
                rendered[sound] = SoundSynthesis.renderBuffer(for: sound)
            }
            self.stateLock.lock()
            self.buffers = rendered
            self.stateLock.unlock()
            self.prepareAndStart()
        }

        // 引擎图变化（采样率 / 输出格式变化）是 macOS 上 AVAudioSession routeChange 的等价信号。
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.audioQueue.async { self.handleConfigurationChange() }
        }

        // 回前台 / 唤醒后重建：对应方案里的“回前台再重建”与打断恢复。
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.audioQueue.async { self.handleConfigurationChange() }
        }
        wakeObserver = NotificationCenter.default.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.audioQueue.async { self.handleConfigurationChange() }
        }
        sleepObserver = NotificationCenter.default.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.audioQueue.async { self.handleConfigurationChange() }
        }

        // 耳机拔插 / 蓝牙切换：直接监听 CoreAudio 默认输出设备变化，
        // 比只等引擎配置变化更早拿到信号（AVAudioSession 的 routeChange/interruption 在 macOS 不可用）。
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.audioQueue.async { self.handleConfigurationChange() }
        }
        deviceListenerBlock = block
        _ = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &deviceAddress,
            audioQueue,
            block
        )
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        if let wakeObserver { NotificationCenter.default.removeObserver(wakeObserver) }
        if let sleepObserver { NotificationCenter.default.removeObserver(sleepObserver) }
        if let deviceListenerBlock {
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &deviceAddress,
                audioQueue,
                deviceListenerBlock
            )
        }
        // deinit 触发时已无外部强引用，audioQueue 内的 block 都只持有 weak self；
        // 这里只捕获引擎/节点对象本身，把它们送回 audioQueue 串行停止。
        let oldEngine = engine
        let oldPlayer = player
        audioQueue.async {
            oldPlayer?.stop()
            oldEngine?.stop()
        }
    }

    // MARK: - 可观测

    public var statusHandler: ((AudioStatus, AudioCounters) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return storedStatusHandler
        }
        set {
            stateLock.lock()
            storedStatusHandler = newValue
            let current = status
            let snapshot = counters
            stateLock.unlock()
            DispatchQueue.main.async { newValue?(current, snapshot) }
        }
    }

    public var currentStatus: AudioStatus {
        stateLock.lock()
        defer { stateLock.unlock() }
        return status
    }

    public var currentEngineState: AudioEngineState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return engineState
    }

    public var currentCounters: AudioCounters {
        stateLock.lock()
        defer { stateLock.unlock() }
        return counters
    }

    /// 只清零计数，不改变引擎运行状态。
    public func resetDiagnostics() {
        stateLock.lock()
        counters = AudioCounters()
        let snapshot = counters
        let current = status
        let handler = storedStatusHandler
        stateLock.unlock()
        DispatchQueue.main.async { handler?(current, snapshot) }
    }

    private func setStatus(_ new: AudioStatus) {
        stateLock.lock()
        let changed = status != new
        if changed { status = new }
        stateLock.unlock()
        if changed { publish() }
    }

    private func publish() {
        stateLock.lock()
        let handler = storedStatusHandler
        let current = status
        let snapshot = counters
        stateLock.unlock()
        DispatchQueue.main.async { handler?(current, snapshot) }
    }

    // MARK: - 音量 / 静音

    public func setVolume(_ volume: Double) {
        stateLock.lock()
        currentVolume = min(1, max(0, volume))
        let value: Float = currentMuted ? 0 : Float(currentVolume)
        stateLock.unlock()
        applyVolume(value)
    }

    public func setMuted(_ muted: Bool) {
        stateLock.lock()
        currentMuted = muted
        let value: Float = muted ? 0 : Float(currentVolume)
        stateLock.unlock()
        applyVolume(value)
    }

    private func applyVolume(_ value: Float) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.player?.volume = value
            self.stateLock.unlock()
        }
    }

    // MARK: - 播放

    /// 敲击音效：主线程只入队，过时即丢（晚到的声音不如没有）。
    public func play(_ sound: SoundID, minimumInterval: TimeInterval = 0.07) {
        enqueue(sound, isPreview: false, minimumInterval: minimumInterval, bypassThrottle: false)
    }

    /// 试听：非阻塞；引擎未就绪时记住最新一次请求，就绪后补播。
    public func preview(_ sound: SoundID) {
        enqueue(sound, isPreview: true, minimumInterval: 0, bypassThrottle: true)
    }

    private func enqueue(
        _ sound: SoundID,
        isPreview: Bool,
        minimumInterval: TimeInterval,
        bypassThrottle: Bool
    ) {
        let now = Date.timeIntervalSinceReferenceDate
        stateLock.lock()
        if !bypassThrottle,
           minimumInterval > 0,
           !AudioDedupe.shouldPlay(
               lastPlayed: lastPlayed,
               now: now,
               sound: sound,
               minimumInterval: minimumInterval
           ) {
            stateLock.unlock()
            return
        }
        lastPlayed[sound] = now
        stateLock.unlock()

        audioQueue.async { [weak self] in
            self?.playOnAudioQueue(sound, isPreview: isPreview)
        }
    }

    private func playOnAudioQueue(_ sound: SoundID, isPreview: Bool) {
        schedule(sound, isPreview: isPreview, allowRetry: true)
    }

    /// 唯一的调度入口，必须在 audioQueue 上执行。
    private func schedule(_ sound: SoundID, isPreview: Bool, allowRetry: Bool) {
        stateLock.lock()
        guard let player, let engine, let buffer = buffers[sound] else {
            stashWhenNotReadyLocked(sound, isPreview: isPreview)
            let current = status
            let needsPrepare = !preparing
            stateLock.unlock()
            publish()
            if needsPrepare, case .idle = current { prepareAndStart() }
            return
        }

        // 状态机前置拦截：engine.isRunning 单独成立不够，节点必须真的在 play。
        guard AudioSchedulingGate.canSchedule(
            state: engineState,
            engineRunning: engine.isRunning,
            nodePlaying: player.isPlaying
        ) else {
            stashWhenNotReadyLocked(sound, isPreview: isPreview)
            let terminal = engineState == .failed
            stateLock.unlock()
            // 已进 .failed 时不再由每次敲击触发重建，交给 UI 的「重试音频」显式恢复。
            if !terminal { invalidateAndRebuild(reason: .configurationChange) }
            return
        }
        stateLock.unlock()

        // NSException 在这里被 ObjC @try/@catch 转成 NSError，不会冒泡到 Swift。
        var nsError: NSError?
        let scheduled = AGSafeScheduleBuffer(player, buffer, 0, &nsError)
        if scheduled { return }

        stateLock.lock()
        counters.scheduleExceptions += 1
        pendingRetry = (sound, isPreview)
        counters.scheduleRetries += 1
        stateLock.unlock()
        publish()

        if allowRetry {
            // 重建图后再调度一次；仍失败则进 .failed 并回调 UI。
            invalidateAndRebuild(reason: .engineStartFailed)
        } else {
            stateLock.lock()
            engineState = .failed
            pendingRetry = nil
            stateLock.unlock()
            setStatus(.degraded(reason: .scheduleFailed))
            publish()
        }
    }

    private func stashWhenNotReadyLocked(_ sound: SoundID, isPreview: Bool) {
        if isPreview {
            pendingPreview = sound
        } else {
            counters.previewDropped += 1
        }
    }

    /// 重建完成后补播：先补失败的调度重试，再补试听请求。
    private func flushPending() {
        stateLock.lock()
        let retry = pendingRetry
        pendingRetry = nil
        let preview = pendingPreview
        pendingPreview = nil
        stateLock.unlock()

        if let retry {
            schedule(retry.sound, isPreview: retry.isPreview, allowRetry: false)
        }
        if let preview {
            enqueue(preview, isPreview: true, minimumInterval: 0, bypassThrottle: true)
        }
    }

    // MARK: - 引擎生命周期（全部在 audioQueue）

    private func prepareAndStart() {
        stateLock.lock()
        if preparing || engine != nil || engineState == .failed {
            stateLock.unlock()
            return
        }
        preparing = true
        engineState = .preparing
        let volume: Float = currentMuted ? 0 : Float(currentVolume)
        let token = startToken + 1
        startToken = token
        counters.startAttempts += 1
        stateLock.unlock()
        setStatus(.preparing)

        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        newEngine.attach(newPlayer)
        // 根因修复：buffer 由 SoundSynthesis 渲染为单声道；若让系统按默认双声道连接，
        // scheduleBuffer 时声道数不匹配会抛 ObjC NSException（被桥接吞掉后表现为永久无声）。
        // 连接时显式指定与 buffer 一致的单声道格式。
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: SoundSynthesis.renderFormat)
        newPlayer.volume = volume

        stateLock.lock()
        self.engine = newEngine
        self.player = newPlayer
        stateLock.unlock()

        startEngine(newEngine, player: newPlayer, token: token, attempt: 1)
    }

    private func startEngine(
        _ target: AVAudioEngine,
        player: AVAudioPlayerNode,
        token: Int,
        attempt: Int
    ) {
        stateLock.lock()
        let valid = token == startToken
        stateLock.unlock()
        guard valid else { return }

        do {
            try target.start()
            if !player.isPlaying { player.play() }
            stateLock.lock()
            preparing = false
            engineState = .playing
            stateLock.unlock()
            setStatus(.ready)
            flushPending()
        } catch {
            stateLock.lock()
            guard token == startToken else {
                stateLock.unlock()
                return
            }
            counters.startFailures += 1
            preparing = false
            engineState = attempt >= 3 ? .failed : .stopped
            stateLock.unlock()
            setStatus(.degraded(reason: .engineStartFailed))
            publish()

            if attempt < 3 {
                let delay = [0.3, 1.0, 2.0][attempt - 1]
                audioQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.startEngine(target, player: player, token: token, attempt: attempt + 1)
                }
            }
        }
    }

    /// 失败后由 UI 显式重试：销毁旧图并在音频队列重建。
    public func restart() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let oldEngine = self.engine
            let oldPlayer = self.player
            self.engine = nil
            self.player = nil
            self.preparing = false
            self.engineState = .stopped
            self.pendingRetry = nil
            self.startToken += 1
            self.stateLock.unlock()

            oldPlayer?.stop()
            oldEngine?.stop()
            self.prepareAndStart()
        }
    }

    private func handleConfigurationChange() {
        stateLock.lock()
        counters.configChanges += 1
        stateLock.unlock()
        publish()
        // 设备切换常在几百毫秒内连发多次，防抖后统一重建。
        scheduleRebuild(reason: .configurationChange)
    }

    private func scheduleRebuild(reason: AudioFailure) {
        configWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.invalidateAndRebuild(reason: reason)
        }
        configWorkItem = work
        audioQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// 状态失效 → 停节点/引擎 → 丢弃旧图 → 重建；全程 audioQueue 串行。
    private func invalidateAndRebuild(reason: AudioFailure) {
        stateLock.lock()
        let oldEngine = engine
        let oldPlayer = player
        engine = nil
        player = nil
        preparing = false
        engineState = .stopped
        startToken += 1
        stateLock.unlock()

        oldPlayer?.stop()
        oldEngine?.stop()

        setStatus(.degraded(reason: reason))
        prepareAndStart()
    }
}
