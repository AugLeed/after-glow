import AVFoundation
import Foundation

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
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1)!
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
    public init() {}
}

/// 基于 AVAudioEngine 的实时播放。
///
/// 本轮修复（清水方案）：
/// - 缓冲渲染、引擎创建与 `engine.start()` 全部离开主线程，在串行音频队列完成；
/// - `try?` 改为 `do/catch` + 状态机，失败可观测且带退避重试；
/// - 监听 `AVAudioEngineConfigurationChange`，设备切换（AirPods）防抖后重建图；
/// - `play` / `preview` 非阻塞；试听在引擎就绪后补播，敲击音效过时即丢；
/// - 音量 / 静音在锁内存值、队列内应用；去重也在队列内，避免数据竞争。
public final class SoundEngine {

    private let audioQueue = DispatchQueue(label: "com.afterglow.audio.io", qos: .userInitiated)
    private let stateLock = NSLock()

    private var status: AudioStatus = .idle
    private var counters = AudioCounters()
    private var storedStatusHandler: ((AudioStatus, AudioCounters) -> Void)?

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var buffers: [SoundID: AVAudioPCMBuffer] = [:]
    private var currentVolume: Double = 0.35
    private var currentMuted = false
    private var lastPlayed: [SoundID: TimeInterval] = [:]
    private var pendingPreview: SoundID?
    private var preparing = false
    private var startToken = 0
    private var configWorkItem: DispatchWorkItem?
    private var configObserver: NSObjectProtocol?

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
            self.prepareEngine()
        }

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.audioQueue.async { self.handleConfigurationChange() }
        }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        player?.stop()
        engine?.stop()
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
        stateLock.lock()
        guard let player, let engine, let buffer = buffers[sound] else {
            if isPreview {
                pendingPreview = sound
            } else {
                counters.previewDropped += 1
            }
            let current = status
            let needsPrepare = !preparing
            stateLock.unlock()
            publish()
            if needsPrepare, case .idle = current { prepareEngine() }
            return
        }

        guard engine.isRunning else {
            if isPreview {
                pendingPreview = sound
            } else {
                counters.previewDropped += 1
            }
            stateLock.unlock()
            publish()
            prepareEngine()
            return
        }
        stateLock.unlock()

        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
    }

    private func flushPendingPreview() {
        stateLock.lock()
        let pending = pendingPreview
        pendingPreview = nil
        stateLock.unlock()
        guard let pending else { return }
        enqueue(pending, isPreview: true, minimumInterval: 0, bypassThrottle: true)
    }

    // MARK: - 引擎生命周期（全部在 audioQueue）

    private func prepareEngine() {
        stateLock.lock()
        if preparing || engine != nil {
            stateLock.unlock()
            return
        }
        preparing = true
        let volume: Float = currentMuted ? 0 : Float(currentVolume)
        let token = startToken + 1
        startToken = token
        counters.startAttempts += 1
        stateLock.unlock()
        setStatus(.preparing)

        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        newEngine.attach(newPlayer)
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: nil)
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
            stateLock.unlock()
            setStatus(.ready)
            flushPendingPreview()
        } catch {
            stateLock.lock()
            guard token == startToken else {
                stateLock.unlock()
                return
            }
            counters.startFailures += 1
            preparing = false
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
            self.startToken += 1
            self.stateLock.unlock()

            oldPlayer?.stop()
            oldEngine?.stop()
            self.prepareEngine()
        }
    }

    private func handleConfigurationChange() {
        stateLock.lock()
        counters.configChanges += 1
        stateLock.unlock()
        publish()

        configWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.rebuildGraph()
        }
        configWorkItem = work
        audioQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// 蓝牙耳机连接/断开会改默认输出格式；停旧引擎并新建图，避免“已 attach”与采样率错配。
    private func rebuildGraph() {
        stateLock.lock()
        let oldEngine = engine
        let oldPlayer = player
        engine = nil
        player = nil
        preparing = false
        let token = startToken + 1
        startToken = token
        stateLock.unlock()

        oldPlayer?.stop()
        oldEngine?.stop()

        setStatus(.degraded(reason: .configurationChange))
        prepareEngine()
    }
}
