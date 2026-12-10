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

/// 基于 AVAudioEngine 的实时播放：启动时一次性合成 6 段短缓冲，
/// 之后每次敲击直接调度播放，不做文件 I/O、不联网。
public final class SoundEngine {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var buffers: [SoundID: AVAudioPCMBuffer] = [:]
    private let lock = NSLock()
    private var currentVolume: Double = 0.35
    private var currentMuted = false
    private var lastPlayed: [SoundID: TimeInterval] = [:]

    public init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: nil)
        for sound in SoundID.allCases {
            buffers[sound] = SoundSynthesis.renderBuffer(for: sound)
        }
        try? engine.start()
        player.play()
    }

    deinit {
        player.stop()
        engine.stop()
    }

    public func setVolume(_ volume: Double) {
        lock.lock()
        defer { lock.unlock() }
        currentVolume = min(1, max(0, volume))
        player.volume = Float(currentMuted ? 0 : currentVolume)
    }

    public func setMuted(_ muted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        currentMuted = muted
        player.volume = Float(muted ? 0 : currentVolume)
    }

    /// 同一音效在极短时间内（默认 70ms）只触发一次，防止长按重复触发。
    public func play(_ sound: SoundID, minimumInterval: TimeInterval = 0.07) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date.timeIntervalSinceReferenceDate
        if let last = lastPlayed[sound], now - last < minimumInterval { return }
        lastPlayed[sound] = now
        guard let buffer = buffers[sound] else { return }
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
    }
}
