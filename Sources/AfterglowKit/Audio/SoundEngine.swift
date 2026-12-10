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
        case .dewdrop: return "清润、落点明确的一滴"
        case .paperwhisper: return "干燥纸面指腹轻叩"
        case .woodtap: return "温润实木，厚实钝短"
        case .chime: return "协和双音回应，不飘"
        case .bubble: return "圆润小泡破开带低频噗"
        case .starlight: return "星光收束成厚实一点叮"
        }
    }
}

/// 确定性伪噪声：按采样序号直接取值，无固定随机状态，便于逐版复现对比。
private enum SeededNoise {
    static func value(index: Int) -> Double {
        var x = 0x2545_F491 &+ UInt64(bitPattern: Int64(index)) &* 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        x ^= x >> 31
        return Double(Int64(bitPattern: x >> 1)) / Double(Int64.max) * 2 - 1
    }
}

/// v0.7 击键力度（纯函数，无随机数、零分配）：
/// 由击键间隔 iki 分三档，再叠固定 7 步微力度循环，消除同档内"每键一样重"。
public enum SoundDynamics {
    public static let tierGain: [Float] = [1.00, 0.88, 0.76]   // L0 / L1 / L2
    public static let microPattern = [0, 1, 0, -1, 0, 1, 0]
    public static let l0MinimumIkiMs: Int64 = 140
    public static let l1MinimumIkiMs: Int64 = 90

    /// iki ≥140ms → L0；90–139ms → L1；<90ms → L2（连打时手指自然变轻）。
    public static func cadenceTier(ikiMs: Int64) -> Int {
        if ikiMs >= l0MinimumIkiMs { return 0 }
        if ikiMs >= l1MinimumIkiMs { return 1 }
        return 2
    }

    public static func microStep(sequence: Int) -> Int {
        let count = microPattern.count
        return microPattern[((sequence % count) + count) % count]
    }

    public static func effectiveTier(cadence: Int, micro: Int) -> Int {
        max(0, min(tierGain.count - 1, cadence + micro))
    }

    public static func tier(ikiMs: Int64, sequence: Int) -> Int {
        effectiveTier(cadence: cadenceTier(ikiMs: ikiMs), micro: microStep(sequence: sequence))
    }
}

/// v0.7 仿真键盘合成器：低中频主体 + 柔化起音瞬态 + 平坦/下沉基频 + 短衰减。
/// 参数逐字照搬红蝶 v0.7 音效规格（LCO-29 会话）：峰值 0.18–0.25、默认音量 0.45、
/// τ 6–14ms、T<80ms、A 3–4.5ms、click 增益 0.03–0.06，合成模型沿用 v0.6。
public enum SoundSynthesis {
    public static let sampleRate: Int = 48_000
    public static let renderFormat = AVAudioFormat(
        standardFormatWithSampleRate: Double(sampleRate), channels: 1
    )!
    public static let variantCount = 3
    /// 默认音量固定 0.45（v0.6 的 0.6 → 0.45）。
    public static let defaultVolume: Float = 0.45

    private static let twoPi = 2.0 * Double.pi

    /// 固定 3 套防重复变体：v0 基准 / v1 频率×0.96 τ×1.08 瞬态×1.10 / v2 频率×1.04 τ×0.92 瞬态×0.90。
    public struct VariantFactors {
        public let pitch: Double
        public let tau: Double
        public let clickGain: Double
    }

    public static func factors(variant: Int) -> VariantFactors {
        switch variant {
        case 1: return VariantFactors(pitch: 0.96, tau: 1.08, clickGain: 1.10)
        case 2: return VariantFactors(pitch: 1.04, tau: 0.92, clickGain: 0.90)
        default: return VariantFactors(pitch: 1.0, tau: 1.0, clickGain: 1.0)
        }
    }

    /// 修正运算符优先级后的轮转：首次 0，之后 0→1→2→0。
    public static func variantIndex(after current: Int?) -> Int {
        ((current ?? -1) + 1) % variantCount
    }

    private struct Partial {
        let ratio: Double
        let gain: Double

        init(_ ratio: Double, _ gain: Double) {
            self.ratio = ratio
            self.gain = gain
        }
    }

    private struct Click {
        let length: Double
        let gain: Double
        let center: Double
        let q: Double

        init(length: Double, gain: Double, center: Double, q: Double) {
            self.length = length
            self.gain = gain
            self.center = center
            self.q = q
        }
    }

    private struct Spec {
        let f0: Double
        let partials: [Partial]
        let glide: Double
        let glideWindow: Double
        let click: Click
        let attack: Double
        let tau: Double
        let tail: Double
        let duration: Double
        let peak: Double
    }

    /// 六张 v0.7 定稿仿真键盘参数表（f0 / 分音 / 滑音 / click / A-τ-L / T / 峰值）。
    /// 逐字照搬红蝶 LCO-29 会话参数表。
    private static func spec(for sound: SoundID) -> Spec {
        switch sound {
        case .dewdrop:
            return Spec(
                f0: 420,
                partials: [Partial(1, 1.00), Partial(2, 0.30), Partial(3, 0.09)],
                glide: 0.02, glideWindow: 0.028,
                click: Click(length: 0.0015, gain: 0.05, center: 1200, q: 1.2),
                attack: 0.004, tau: 0.009, tail: 0.008,
                duration: 0.056, peak: 0.20
            )
        case .paperwhisper:
            return Spec(
                f0: 300,
                partials: [Partial(1, 0.60), Partial(1.5, 0.22), Partial(2.5, 0.08)],
                glide: 0, glideWindow: 0,
                click: Click(length: 0.002, gain: 0.04, center: 2400, q: 0.8),
                attack: 0.0035, tau: 0.007, tail: 0.007,
                duration: 0.048, peak: 0.18
            )
        case .woodtap:
            return Spec(
                f0: 196,
                partials: [Partial(0.5, 0.12), Partial(1, 1.00), Partial(2, 0.24), Partial(3, 0.08)],
                glide: 0.01, glideWindow: 0.018,
                click: Click(length: 0.002, gain: 0.06, center: 800, q: 1.5),
                attack: 0.004, tau: 0.013, tail: 0.010,
                duration: 0.068, peak: 0.25
            )
        case .chime:
            // 392Hz(G4) + 490Hz(B4) 大三度协和，各自 +2×0.10。
            return Spec(
                f0: 392,
                partials: [
                    Partial(1, 1.00), Partial(2, 0.10),
                    Partial(1.25, 1.00), Partial(2.5, 0.10),
                ],
                glide: 0.008, glideWindow: 0.036,
                click: Click(length: 0.001, gain: 0.03, center: 1800, q: 1.0),
                attack: 0.0045, tau: 0.014, tail: 0.012,
                duration: 0.076, peak: 0.22
            )
        case .bubble:
            return Spec(
                f0: 340,
                partials: [Partial(1, 0.80), Partial(2, 0.20)],
                glide: 0.03, glideWindow: 0.016,
                click: Click(length: 0.0015, gain: 0.05, center: 1600, q: 1.0),
                attack: 0.003, tau: 0.006, tail: 0.006,
                duration: 0.044, peak: 0.19
            )
        case .starlight:
            return Spec(
                f0: 523,
                partials: [Partial(1, 1.00), Partial(1.25, 0.34), Partial(1.5, 0.18)],
                glide: 0.015, glideWindow: 0.022,
                click: Click(length: 0.0015, gain: 0.04, center: 2200, q: 1.0),
                attack: 0.004, tau: 0.012, tail: 0.011,
                duration: 0.072, peak: 0.23
            )
        }
    }

    /// 分音相位的解析积分：f(t)=f0·k·(1-glide·min(t/G,1))，相位连续，无逐帧跳变爆音。
    private static func phase(f0: Double, ratio: Double, t: Double, glide: Double, window: Double) -> Double {
        guard t > 0 else { return 0 }
        guard glide > 0, window > 0 else { return twoPi * f0 * ratio * t }
        if t <= window {
            return twoPi * f0 * ratio * (t - glide * t * t / (2 * window))
        }
        let atWindow = window - glide * window / 2
        return twoPi * f0 * ratio * (atWindow + (1 - glide) * (t - window))
    }

    /// 高斯窗余弦 FIR 带通：固定 LCG 种子，纯函数可复现；>4kHz 自然滚降。
    private static func bandpassNoise(center: Double, q: Double, index: Int) -> Double {
        let sigma = Double(sampleRate) / (twoPi * (center / q))
        let radius = max(1, Int(ceil(sigma * 3)))
        var acc = 0.0
        var weight = 0.0
        for k in -radius...radius {
            let w = cos(twoPi * center * Double(k) / Double(sampleRate))
                * exp(-0.5 * Double(k * k) / (sigma * sigma))
            acc += w * SeededNoise.value(index: index + k)
            weight += abs(w)
        }
        return weight > 0 ? acc / weight : 0
    }

    public static func duration(for sound: SoundID, variant: Int = 0) -> Double {
        spec(for: sound).duration  // 变体只改音高/衰减/瞬态，不改时长
    }

    /// t 单位为秒，返回单个采样；相位连续、首尾由 fade 归零。
    public static func sample(
        _ sound: SoundID,
        at t: Double,
        seed: UInt64 = 0x2545_F491,
        variant: Int = 0
    ) -> Float {
        _ = seed
        let spec = spec(for: sound)
        let factors = factors(variant: variant)
        guard t > 0, t < spec.duration else { return 0 }

        var body = 0.0
        for partial in spec.partials {
            body += partial.gain * sin(
                phase(
                    f0: spec.f0 * factors.pitch,
                    ratio: partial.ratio,
                    t: t,
                    glide: spec.glide,
                    window: spec.glideWindow
                )
            )
        }

        let index = Int(t * Double(sampleRate))
        let n = bandpassNoise(
            center: spec.click.center, q: spec.click.q, index: index
        )
        let clickWindow = 0.5 - 0.5 * cos(
            Double.pi * min(1, max(0, (spec.click.length - t) / spec.click.length))
        )
        let click = spec.click.gain * factors.clickGain
            * n * exp(-t / (spec.click.length / 3)) * clickWindow

        let attack = 0.5 - 0.5 * cos(Double.pi * min(1, max(0, t / spec.attack)))
        let tail = 0.5 - 0.5 * cos(
            Double.pi * min(1, max(0, (spec.duration - t) / spec.tail))
        )
        let fade = attack * tail
        let value = (body * exp(-t / (spec.tau * factors.tau)) + click) * fade
        return Float(max(-1.0, min(1.0, value)))
    }

    /// 启动时一次性预渲染 6 套 ×3 变体 ×3 力度档 = 54 个 buffer 常驻；
    /// play 路径零 DSP、零分配、无等待。
    public static func prepareAll() -> [SoundID: [[AVAudioPCMBuffer]]] {
        var result: [SoundID: [[AVAudioPCMBuffer]]] = [:]
        for sound in SoundID.allCases {
            result[sound] = (0..<variantCount).map { variant in
                (0..<SoundDynamics.tierGain.count).map { tier in
                    renderBuffer(
                        for: sound, variant: variant,
                        tierGain: SoundDynamics.tierGain[tier]
                    )
                }
            }
        }
        return result
    }

    /// 渲染后处理顺序不可颠倒：去 DC → 归一化到该套基准峰值 → × tierGain → 首尾归零。
    /// 先归一化再乘力度，保证三档只差响度、音色完全一致；每档峰值 = 基准 peak × tierGain。
    public static func renderBuffer(
        for sound: SoundID,
        variant: Int = 0,
        tierGain: Float = 1.0
    ) -> AVAudioPCMBuffer {
        let format = renderFormat
        let frameCount = AVAudioFrameCount(Double(sampleRate) * duration(for: sound, variant: variant))
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        guard let channel = buffer.floatChannelData?[0] else { return buffer }

        for i in 0..<Int(frameCount) {
            channel[i] = sample(sound, at: Double(i) / Double(sampleRate), variant: variant)
        }

        // 去 DC → 线性归一化到该套峰值 → 首尾各 1 sample 强制置 0。
        var mean: Float = 0
        for i in 0..<Int(frameCount) { mean += channel[i] }
        mean /= Float(frameCount)
        var peak: Float = 0
        for i in 0..<Int(frameCount) {
            channel[i] -= mean
            peak = max(peak, abs(channel[i]))
        }
        let target = Float(spec(for: sound).peak)
        if peak > 0 {
            let scale = target / peak
            for i in 0..<Int(frameCount) { channel[i] *= scale }
        }
        if tierGain != 1.0 {
            for i in 0..<Int(frameCount) { channel[i] *= tierGain }
        }
        channel[0] = 0
        if frameCount > 1 { channel[Int(frameCount) - 1] = 0 }
        return buffer
    }
}

// MARK: - 音频状态（仅状态/计数，无内容）

public enum AudioFailure: String, Codable, CaseIterable, Equatable, Sendable {
    case engineStartFailed
    case configurationChange
    case scheduleFailed
}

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

public enum AudioEngineState: String, Equatable, Sendable {
    case stopped
    case preparing
    case playing
    case failed
}

/// 调度准入纯函数：引擎与节点必须同时在跑，AVAudioPlayerNode 才不会抛 NSException。
public enum AudioSchedulingGate {
    public static func canSchedule(
        state: AudioEngineState,
        engineRunning: Bool,
        nodePlaying: Bool
    ) -> Bool {
        state == .playing && engineRunning && nodePlaying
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

/// 试听连点抑制（纯函数；单位点击防抖，不是击键去重）。
public enum AudioPreviewDebounce {
    public static func shouldAccept(lastAcceptedAt: TimeInterval?, now: TimeInterval, interval: TimeInterval) -> Bool {
        guard let last = lastAcceptedAt else { return true }
        return now - last >= interval
    }
}

/// 基于 AVAudioEngine 的零延迟播放。
///
/// v0.6（红蝶方案）：18 个 buffer 启动时预渲染常驻；引擎/节点常驻；
/// play 在主线程直接经 ObjC @try/@catch 桥接 `scheduleBuffer(at: nil)`；
/// 没有 70ms 去重、没有 async 入队、没有按键路径上的 DSP 或分配。
/// 设备切换/打断只在后台重建引擎，不在敲击路径上。
public final class SoundEngine {

    private let stateLock = NSLock()
    private let rebuildQueue = DispatchQueue(label: "com.afterglow.audio.rebuild", qos: .userInitiated)

    private var status: AudioStatus = .idle
    private var engineState: AudioEngineState = .stopped
    private var counters = AudioCounters()
    private var storedStatusHandler: ((AudioStatus, AudioCounters) -> Void)?

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var buffers: [SoundID: [[AVAudioPCMBuffer]]] = [:]
    private var cursor: [SoundID: Int] = [:]
    private var seq = 0
    private var lastKeyDownMs: Int64 = 0
    private var currentVolume: Double = Double(SoundSynthesis.defaultVolume)
    private var currentMuted = false
    private var rebuildWork: DispatchWorkItem?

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
        // 启动预渲染常驻：按键路径不再做合成与分配。
        buffers = SoundSynthesis.prepareAll()
        counters.startAttempts += 1
        startEngine()
        installObservers()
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
                rebuildQueue,
                deviceListenerBlock
            )
        }
        let oldEngine = engine
        let oldPlayer = player
        oldPlayer?.stop()
        oldEngine?.stop()
    }

    // MARK: - 生命周期

    private func startEngine() {
        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        newEngine.attach(newPlayer)
        // 连接格式必须与预渲染 buffer 一致（单声道），否则 scheduleBuffer 抛 NSException。
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: SoundSynthesis.renderFormat)
        newPlayer.volume = currentMuted ? 0 : Float(currentVolume)
        newEngine.prepare()

        do {
            try newEngine.start()
            if !newPlayer.isPlaying { newPlayer.play() }
            engine = newEngine
            player = newPlayer
            engineState = .playing
            status = .ready
        } catch {
            counters.startFailures += 1
            engine = nil
            player = nil
            engineState = .failed
            status = .degraded(reason: .engineStartFailed)
        }
        publish()
    }

    private func installObservers() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in self?.scheduleRebuild() }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.scheduleRebuild() }
        wakeObserver = NotificationCenter.default.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.scheduleRebuild() }
        sleepObserver = NotificationCenter.default.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.scheduleRebuild() }

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRebuild()
        }
        deviceListenerBlock = block
        _ = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &deviceAddress,
            rebuildQueue,
            block
        )
    }

    /// 设备变化防抖重建：只在后台做，敲击路径永不等待。
    private func scheduleRebuild() {
        stateLock.lock()
        counters.configChanges += 1
        stateLock.unlock()
        publish()
        rebuildWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rebuild() }
        rebuildWork = work
        rebuildQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func rebuild() {
        stateLock.lock()
        let oldEngine = engine
        let oldPlayer = player
        engine = nil
        player = nil
        engineState = .stopped
        stateLock.unlock()

        oldPlayer?.stop()
        oldEngine?.stop()
        counters.startAttempts += 1
        startEngine()
    }

    /// 失败后由 UI 显式重试。
    public func restart() {
        rebuildQueue.async { [weak self] in self?.rebuild() }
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

    public func resetDiagnostics() {
        stateLock.lock()
        counters = AudioCounters()
        let snapshot = counters
        let current = status
        let handler = storedStatusHandler
        stateLock.unlock()
        DispatchQueue.main.async { handler?(current, snapshot) }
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
        player?.volume = value
        stateLock.unlock()
    }

    public func setMuted(_ muted: Bool) {
        stateLock.lock()
        currentMuted = muted
        let value: Float = muted ? 0 : Float(currentVolume)
        player?.volume = value
        stateLock.unlock()
    }

    // MARK: - 播放（主线程直调，零延迟）

    /// 敲击音效：一次预渲染 buffer 入队，无去重、无 async、无分配。
    /// v0.7：按击键间隔选力度档 + 7 步微力度；变体 0→1→2 轮转。
    public func play(_ sound: SoundID) {
        scheduleDirect(sound)
    }

    public func preview(_ sound: SoundID) {
        scheduleDirect(sound)
    }

    private func nowMs() -> Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }

    private func scheduleDirect(_ sound: SoundID) {
        let now = nowMs()
        stateLock.lock()
        let gap = now - lastKeyDownMs
        lastKeyDownMs = now
        let tier = SoundDynamics.tier(ikiMs: gap, sequence: seq)
        seq &+= 1

        guard let player, let engine,
              let variants = buffers[sound],
              AudioSchedulingGate.canSchedule(
                  state: engineState,
                  engineRunning: engine.isRunning,
                  nodePlaying: player.isPlaying
              ) else {
            counters.previewDropped += 1
            stateLock.unlock()
            publish()
            scheduleRebuild()
            return
        }
        let variant = SoundSynthesis.variantIndex(after: cursor[sound])
        cursor[sound] = variant
        let buffer = variants[variant][tier]
        stateLock.unlock()

        // NSException 由 ObjC @try/@catch 转成 NSError，绝不冒泡到 Swift 进程。
        var nsError: NSError?
        let scheduled = AGSafeScheduleBuffer(player, buffer, 0, &nsError)
        if !scheduled {
            stateLock.lock()
            counters.scheduleExceptions += 1
            stateLock.unlock()
            publish()
            scheduleRebuild()
        }
    }
}
