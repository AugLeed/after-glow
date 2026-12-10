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
        case .dewdrop: return "清透轻盈，一滴落入水面的满足感"
        case .paperwhisper: return "轻柔私密，纸张摩挲的细腻沙沙"
        case .woodtap: return "温润扎实，指节轻敲木桌的短促质感"
        case .chime: return "清脆空灵，一闪而过的明亮"
        case .bubble: return "俏皮圆润，轻盈的一啵"
        case .starlight: return "梦幻闪烁，星尘般的细腻"
        }
    }
}

/// 确定性伪噪声：按采样序号直接取值，无跨帧状态，便于测试复现；不是加密用途。
private enum SeededNoise {
    static func value(seed: UInt64, index: Int) -> Double {
        var x = seed &+ UInt64(bitPattern: Int64(index)) &* 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        x ^= x >> 31
        return Double(Int64(bitPattern: x >> 1)) / Double(Int64.max) * 2 - 1
    }
}

/// 6 套音效的纯函数合成器（Apple 式反馈音：纯净波形、利落起音、指数衰减、首尾归零）。
/// 参数逐字照搬红蝶 v0.4 音效规格（LCO-17 交付消息 1b646e7a）。
public enum SoundSynthesis {
    public static let sampleRate: Int = 44_100

    /// 渲染 buffer 与节点连接必须共用同一格式（单声道），否则声道数不匹配会抛 NSException。
    public static let renderFormat = AVAudioFormat(
        standardFormatWithSampleRate: Double(sampleRate), channels: 1
    )!

    private static let twoPi = 2.0 * Double.pi

    /// 每次触发从不同变体取一个：音高 ±3%、时长 ±10%，防重复触发的机械感。
    public static let variantCount = 4

    public static func pitchScale(variant: Int) -> Double {
        switch variant {
        case 1: return 0.97
        case 2: return 1.03
        case 3: return 1.01
        default: return 1.0
        }
    }

    public static func durationScale(variant: Int) -> Double {
        switch variant {
        case 1: return 1.10
        case 2: return 0.90
        case 3: return 1.05
        default: return 1.0
        }
    }

    /// 单个分音：起始/终止频率（相等即定频）、滑音时长、幅度、错开触发、独立衰减常数。
    private struct Partial {
        let f0: Double
        let f1: Double
        let glide: Double
        let amplitude: Double
        let onset: Double
        let tau: Double

        init(
            _ f0: Double,
            _ f1: Double? = nil,
            glide: Double = 0,
            amplitude: Double,
            onset: Double = 0,
            tau: Double = 0
        ) {
            self.f0 = f0
            self.f1 = f1 ?? f0
            self.glide = glide
            self.amplitude = amplitude
            self.onset = onset
            self.tau = tau
        }
    }

    private struct Noise {
        enum Kind { case bandpass, transient }
        let kind: Kind
        let length: Double
        let amplitude: Double
        let center: Double
        let q: Double

        init(
            kind: Kind, length: Double, amplitude: Double,
            center: Double = 0, q: Double = 0
        ) {
            self.kind = kind
            self.length = length
            self.amplitude = amplitude
            self.center = center
            self.q = q
        }
    }

    private struct Spec {
        let duration: Double
        let attack: Double
        let decayTau: Double
        let tail: Double
        let peak: Double
        let norm: Double
        let partials: [Partial]
        let noise: Noise?
    }

    /// 六张定稿参数表：波形/基频/泛音/包络/时长/峰值/情绪。配色与观感由 mood 描述。
    private static func spec(for sound: SoundID) -> Spec {
        switch sound {
        case .dewdrop:
            // 正弦上滑 720→1180Hz / 28ms；1×a=1.0，2×a=0.18；attack 1.5ms，τ=26ms，尾 5ms；95ms，峰值 0.22
            return Spec(
                duration: 0.095, attack: 0.0015, decayTau: 0.026, tail: 0.005,
                peak: 0.22, norm: 1.0 / 1.18,
                partials: [
                    Partial(720, 1180, glide: 0.028, amplitude: 1.0),
                    Partial(1440, 2360, glide: 0.028, amplitude: 0.18),
                ],
                noise: nil
            )
        case .paperwhisper:
            // 带通白噪声 2.2kHz / Q≈0.7 + 280Hz 正弦 a=0.08；attack 3ms，τ=16ms，尾 5ms；58ms，峰值 0.10
            return Spec(
                duration: 0.058, attack: 0.003, decayTau: 0.016, tail: 0.005,
                peak: 0.10, norm: 1.0 / 1.08,
                partials: [Partial(280, amplitude: 0.08)],
                noise: Noise(kind: .bandpass, length: 0.058, amplitude: 1.0, center: 2200, q: 0.7)
            )
        case .woodtap:
            // 420Hz a=1.0 τ=22ms + 2.01× a=0.30 τ=10ms + 2.98× a=0.10 τ=7ms；attack 1ms，尾 5ms；75ms，峰值 0.24
            return Spec(
                duration: 0.075, attack: 0.001, decayTau: 0, tail: 0.005,
                peak: 0.24, norm: 1.0 / 1.40,
                partials: [
                    Partial(420, amplitude: 1.0, tau: 0.022),
                    Partial(420 * 2.01, amplitude: 0.30, tau: 0.010),
                    Partial(420 * 2.98, amplitude: 0.10, tau: 0.007),
                ],
                noise: nil
            )
        case .chime:
            // 协和三正弦 C6=1046.5 a=1.0 / G6=1568 a=0.5 / C7=2093 a=0.14；软起 3ms，τ=42ms，尾 6ms；140ms，峰值 0.18
            return Spec(
                duration: 0.140, attack: 0.003, decayTau: 0.042, tail: 0.006,
                peak: 0.18, norm: 1.0 / 1.64,
                partials: [
                    Partial(1046.5, amplitude: 1.0),
                    Partial(1568, amplitude: 0.5),
                    Partial(2093, amplitude: 0.14),
                ],
                noise: nil
            )
        case .bubble:
            // 正弦上滑 480→880Hz / 22ms；2×a=0.10 + 1.5ms 起音噪声 a=0.05；attack 1ms，τ=14ms，尾 5ms；52ms，峰值 0.20
            return Spec(
                duration: 0.052, attack: 0.001, decayTau: 0.014, tail: 0.005,
                peak: 0.20, norm: 1.0 / 1.15,
                partials: [
                    Partial(480, 880, glide: 0.022, amplitude: 1.0),
                    Partial(960, 1760, glide: 0.022, amplitude: 0.10),
                ],
                noise: Noise(kind: .transient, length: 0.0015, amplitude: 0.05)
            )
        case .starlight:
            // E6=1318.5@t0 a=0.6 / A6=1760@t11ms a=0.5 / E7=2637@t22ms a=0.35；每音 attack 2ms τ=22ms，整体尾 5ms；70ms，峰值 0.14
            return Spec(
                duration: 0.070, attack: 0.002, decayTau: 0.022, tail: 0.005,
                peak: 0.14, norm: 1.0 / 1.45,
                partials: [
                    Partial(1318.5, amplitude: 0.6, onset: 0),
                    Partial(1760, amplitude: 0.5, onset: 0.011),
                    Partial(2637, amplitude: 0.35, onset: 0.022),
                ],
                noise: nil
            )
        }
    }

    /// 统一包络：raised-cosine 淡入 + 指数衰减 + 尾淡出，首尾归零无爆音。
    private static func envelope(
        t: Double, attack: Double, tau: Double, tail: Double, duration: Double
    ) -> Double {
        guard t > 0, t < duration else { return 0 }
        var e: Double
        if t < attack {
            e = 0.5 - 0.5 * cos(Double.pi * t / attack)
        } else {
            e = exp(-(t - attack) / tau)
        }
        if t > duration - tail {
            e *= 0.5 - 0.5 * cos(Double.pi * (duration - t) / tail)
        }
        return e
    }

    /// 滑音积分相位：线性扫频 f(t) 的 integral(2πf dt)，避免用 sin(2πf(t)·t) 的相位错误。
    private static func glidePhase(t: Double, f0: Double, f1: Double, glide: Double) -> Double {
        guard t > 0 else { return 0 }
        guard glide > 0, f1 != f0 else { return twoPi * f0 * t }
        let g = min(t, glide)
        let atGlide = twoPi * (f0 * g + (f1 - f0) * g * g / (2 * glide))
        guard t > glide else { return atGlide }
        return atGlide + twoPi * f1 * (t - glide)
    }

    /// 高斯窗余弦 FIR 带通：中心 2.2kHz、Q≈0.7，无跨帧状态，纯函数可复现。
    private static func bandpassNoise(seed: UInt64, index: Int, center: Double, q: Double) -> Double {
        let sigma = Double(sampleRate) / (twoPi * (center / q))
        let radius = max(1, Int(ceil(sigma * 3)))
        var acc = 0.0
        var weight = 0.0
        for k in -radius...radius {
            let w = cos(twoPi * center * Double(k) / Double(sampleRate))
                * exp(-0.5 * Double(k * k) / (sigma * sigma))
            acc += w * SeededNoise.value(seed: seed, index: index + k)
            weight += abs(w)
        }
        return weight > 0 ? acc / weight : 0
    }

    public static func duration(for sound: SoundID, variant: Int = 0) -> Double {
        spec(for: sound).duration * durationScale(variant: variant)
    }

    /// t 单位为秒，输出已限制幅度的采样值；峰值按分音感知响度分层，均 ≤ 0.24。
    public static func sample(
        _ sound: SoundID,
        at t: Double,
        seed: UInt64 = 0x5EED,
        variant: Int = 0
    ) -> Float {
        let spec = spec(for: sound)
        let scale = durationScale(variant: variant)
        let duration = spec.duration * scale
        guard t > 0, t < duration else { return 0 }

        var source = 0.0
        for partial in spec.partials {
            let onset = partial.onset * scale
            let local = t - onset
            guard local > 0 else { continue }
            let tau = (partial.tau > 0 ? partial.tau : spec.decayTau) * scale
            let env = envelope(
                t: local,
                attack: spec.attack * scale,
                tau: tau,
                tail: spec.tail * scale,
                duration: duration - onset
            )
            let phase = glidePhase(
                t: local,
                f0: partial.f0 * pitchScale(variant: variant),
                f1: partial.f1 * pitchScale(variant: variant),
                glide: partial.glide * scale
            )
            source += partial.amplitude * sin(phase) * env
        }

        if let noise = spec.noise {
            let onset = 0.0
            let local = t - onset
            let index = Int(t * Double(sampleRate))
            switch noise.kind {
            case .bandpass:
                let n = bandpassNoise(
                    seed: seed ^ 0x5A17, index: index, center: noise.center, q: noise.q
                )
                let env = envelope(
                    t: local, attack: spec.attack * scale, tau: spec.decayTau * scale,
                    tail: spec.tail * scale, duration: duration
                )
                source += noise.amplitude * n * env
            case .transient:
                let n = SeededNoise.value(seed: seed ^ 0xA5A5, index: index)
                source += noise.amplitude * n * max(0, 1 - local / noise.length)
            }
        }

        let value = spec.peak * spec.norm * source
        return Float(max(-1.0, min(1.0, value)))
    }

    public static func renderBuffer(for sound: SoundID, variant: Int = 0) -> AVAudioPCMBuffer {
        let format = renderFormat
        let frameCount = AVAudioFrameCount(Double(sampleRate) * duration(for: sound, variant: variant))
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        guard let channel = buffer.floatChannelData?[0] else { return buffer }
        var peak: Float = 0
        for i in 0..<Int(frameCount) {
            let v = sample(sound, at: Double(i) / Double(sampleRate), variant: variant)
            channel[i] = v
            peak = max(peak, abs(v))
        }
        // 归一化到定稿峰值，分音叠加不超目标；首尾强制归零，杜绝 click/pop。
        let target = Float(spec(for: sound).peak)
        if peak > 0, abs(peak - target) > 0.0001 {
            let scale = target / peak
            for i in 0..<Int(frameCount) { channel[i] *= scale }
        }
        if frameCount > 1 { channel[Int(frameCount) - 1] = 0 }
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
    private var buffers: [SoundID: [AVAudioPCMBuffer]] = [:]
    private var currentVolume: Double = 0.6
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
            var rendered: [SoundID: [AVAudioPCMBuffer]] = [:]
            for sound in SoundID.allCases {
                for variant in 0..<SoundSynthesis.variantCount {
                    rendered[sound, default: []].append(
                        SoundSynthesis.renderBuffer(for: sound, variant: variant)
                    )
                }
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
        guard let player, let engine,
              let variants = buffers[sound],
              let buffer = variants.randomElement() else {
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
