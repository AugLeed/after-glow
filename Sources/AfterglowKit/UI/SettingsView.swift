import AppKit
import SwiftUI

public struct SettingsView: View {
    @ObservedObject public var settings: AppSettings
    @ObservedObject public var permissions: PermissionCoordinator
    @ObservedObject public var diagnostics: AppDiagnostics
    private let coordinator: AfterglowCoordinator
    @State private var newReminderName: String = ""
    @Environment(\.scenePhase) private var scenePhase

    public init(settings: AppSettings, coordinator: AfterglowCoordinator) {
        self.settings = settings
        self.coordinator = coordinator
        self.permissions = coordinator.permissions
        self.diagnostics = coordinator.diagnostics
    }

    public var body: some View {
        TabView {
            appearanceTab
                .tabItem { Label("外观", systemImage: "paintbrush") }
            soundTab
                .tabItem { Label("声音", systemImage: "speaker.wave.2") }
            reminderTab
                .tabItem { Label("提醒", systemImage: "bell") }
            privacyTab
                .tabItem { Label("隐私", systemImage: "hand.raised") }
        }
        .frame(width: 540, height: 480)
    }

    // MARK: - 外观

    private var appearanceTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                sectionTitle("余韵主题", subtitle: "低饱和、半透明，只在光标旁轻轻回应")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], spacing: 10) {
                    ForEach(ThemeID.allCases) { theme in
                        Button {
                            settings.selectedTheme = theme
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Circle()
                                        .fill(themeColor(theme))
                                        .frame(width: 12, height: 12)
                                    Text(theme.displayName)
                                        .fontWeight(settings.selectedTheme == theme ? .semibold : .regular)
                                }
                                Text(theme.englishName).font(.caption).foregroundColor(.secondary)
                                Text(theme.mood).font(.caption2).foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(settings.selectedTheme == theme
                                          ? Color.accentColor.opacity(0.12)
                                          : Color.secondary.opacity(0.06))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Divider()

                sliderRow(
                    title: "余韵条长度",
                    value: Binding(
                        get: { settings.barLength },
                        set: { settings.barLength = $0 }
                    ),
                    range: 48...160,
                    format: { "\(Int($0)) pt" }
                )
                sliderRow(
                    title: "停手休眠",
                    value: Binding(
                        get: { settings.idleSleepSeconds },
                        set: { settings.idleSleepSeconds = $0 }
                    ),
                    range: 1...10,
                    format: { String(format: "%.1f 秒", $0) }
                )
                Text("停手约 3 秒后动效收束，CPU 占用回到近 0。")
                    .font(.caption).foregroundColor(.secondary)
            }
            .padding(20)
        }
    }

    // MARK: - 声音

    private var soundTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                sectionTitle("敲击音效", subtitle: "实时合成，短、轻、默认低音量")
                ForEach(SoundID.allCases) { sound in
                    HStack {
                        Button {
                            settings.selectedSound = sound
                            coordinator.previewSound(sound)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: settings.selectedSound == sound
                                      ? "checkmark.circle.fill" : "circle")
                                VStack(alignment: .leading) {
                                    Text("\(sound.displayName)  ·  \(sound.englishName)")
                                    Text(sound.mood).font(.caption).foregroundColor(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        Button("试听") { coordinator.previewSound(sound) }
                            .buttonStyle(.borderless)
                    }
                }

                Divider()
                sliderRow(
                    title: "音量",
                    value: Binding(
                        get: { settings.volume },
                        set: { settings.volume = $0 }
                    ),
                    range: 0...1,
                    format: { String(format: "%d%%", Int($0 * 100)) }
                )
                Toggle("全局静音", isOn: $settings.isMuted)
                Text(audioStatusText)
                    .font(.caption).foregroundColor(.secondary)
                if case .degraded = diagnostics.audio {
                    Button("重试音频") { coordinator.retryAudio() }
                        .buttonStyle(.borderless)
                }
                Text("长按同一键不重复触发；不做任何突兀高频或持续音。")
                    .font(.caption).foregroundColor(.secondary)
            }
            .padding(20)
        }
    }

    private var audioStatusText: String {
        switch diagnostics.audio {
        case .idle: return "声音：待准备"
        case .preparing: return "声音：准备中…"
        case .ready: return "声音：就绪"
        case .degraded(let reason):
            switch reason {
            case .engineStartFailed: return "声音暂不可用：音频设备忙，可稍后重试"
            case .configurationChange: return "音频设备已变化，正在重新配置…"
            case .scheduleFailed: return "声音暂不可用：调度失败（已重试一次），请点「重试音频」"
            }
        }
    }

    // MARK: - 提醒

    private var reminderTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                sectionTitle("定时提醒", subtitle: "浅浅一挥而过，不弹窗不抢焦点")
                Toggle("启用提醒", isOn: $settings.reminderMasterEnabled)
                sliderRow(
                    title: "气泡展示时长",
                    value: Binding(
                        get: { settings.bubbleDurationSeconds },
                        set: { settings.bubbleDurationSeconds = $0 }
                    ),
                    range: 2...6,
                    step: 0.5,
                    format: { String(format: "%.1f 秒", $0) }
                )
                Text("同时最多 5 个气泡排队；前面的消失后后面的自动补齐。")
                    .font(.caption).foregroundColor(.secondary)

                // 值式 ForEach + 按 id 的逐行绑定：不再用 $settings.reminders 的下标绑定，
                // 避免迭代中修改数组导致绑定失效 / SwiftUI 重入崩溃。
                ForEach(settings.reminders, id: \.id) { task in
                    ReminderRow(
                        task: Binding(
                            get: { settings.reminders.first(where: { $0.id == task.id }) ?? task },
                            set: { settings.updateReminder($0) }
                        ),
                        onDelete: {
                            // 结构变更延后一拍，避开当前 SwiftUI 更新周期。
                            let id = task.id
                            DispatchQueue.main.async {
                                settings.removeReminder(id: id)
                            }
                        }
                    )
                }

                HStack {
                    TextField("新提醒名称，如「护眼」", text: $newReminderName)
                        .textFieldStyle(.roundedBorder)
                    Button("添加") {
                        let name = newReminderName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty else { return }
                        newReminderName = ""
                        DispatchQueue.main.async {
                            _ = settings.addReminder(name: name)
                        }
                    }
                }

                Divider()
                sliderRow(
                    title: "离开判定",
                    value: Binding(
                        get: { settings.reminderIdleThresholdSeconds },
                        set: { settings.reminderIdleThresholdSeconds = $0 }
                    ),
                    range: 30...300,
                    format: { "\(Int($0)) 秒" }
                )
                Text("全屏、演示、密码框、锁屏与离开状态不触发，也不补发。")
                    .font(.caption).foregroundColor(.secondary)
            }
            .padding(20)
        }
    }

    // MARK: - 隐私

    private var privacyTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                sectionTitle("隐私红线", subtitle: "看得见的克制，也是可以审计的实现")
                // 读 @Published 的 permissions.state 派生，而不是静态计算属性——后者不触发 SwiftUI 刷新。
                HStack {
                    Image(systemName: PermissionDisplay.accessibilityGranted(for: permissions.state)
                          ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    Text(PermissionDisplay.accessibilityGranted(for: permissions.state)
                         ? "辅助功能：已授予" : "辅助功能：未授予")
                }
                Button("打开系统设置 · 辅助功能") {
                    permissions.requestAccessibility()
                }

                HStack {
                    Image(systemName: PermissionDisplay.inputMonitoringGranted(for: permissions.state)
                          ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    Text(PermissionDisplay.inputMonitoringGranted(for: permissions.state)
                         ? "输入监控：已授予"
                         : "输入监控：未授予（需在系统设置添加本应用，可能需重启）")
                }
                Button("请求输入监控授权") {
                    permissions.requestInputMonitoring()
                }
                Button("打开系统设置 · 输入监控") {
                    permissions.openInputMonitoringSettings()
                }
                Text("当前权限状态：\(permissions.state.rawValue)")
                    .font(.caption).foregroundColor(.secondary)

                if permissions.reAuthorizationNeeded {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("检测到代码签名变化（ad-hoc 重签），系统授权条目可能已失效，需重新授权：")
                            .font(.caption).foregroundColor(.orange)
                        Text(PermissionCoordinator.reAuthorizationGuidance)
                            .font(.caption2).foregroundColor(.secondary)
                    }
                }
                if PermissionDisplay.needsRestart(for: permissions.state) {
                    Text("需重启：删除旧条目后请完全退出 App 再打开，否则系统不会加载新的授权条目。")
                        .font(.caption2).foregroundColor(.orange)
                }

                #if DEBUG
                DisclosureGroup("权限诊断（仅 DEBUG）") {
                    Text(permissions.debugDiagnosticsSummary(scenePhase: "\(scenePhase)"))
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                }
                #endif

                Divider()
                Text("今日击键数").font(.headline)
                Text("\(coordinator.todayKeystrokes)")
                    .font(.system(size: 40, weight: .light, design: .rounded))

                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    privacyLine("只监听键盘事件，不读取、不记录、不上传任何输入文字内容。")
                    privacyLine("反馈只来自键位与节奏；实现里没有任何取字符的 API 调用。")
                    privacyLine("击键计数仅存本地，文件位于 ~/Library/Application Support/Afterglow/。")
                    privacyLine("敏感场景（密码框/全屏/演示/锁屏）自动隐身；空闲超过阈值不触发提醒。")
                    privacyLine("无联网、无账号、无遥测；源码公开可审计。")
                }

                Divider()
                DisclosureGroup("诊断（仅状态计数，不含输入内容）") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(diagnostics.summary())
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                        HStack {
                            Button("复制诊断信息") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(diagnostics.summary(), forType: .string)
                            }
                            Button("清零诊断") {
                                coordinator.resetDiagnostics()
                            }
                        }
                        Text("诊断只在内存中，不落盘、不上传，重启后清零。")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                }
            }
            .padding(20)
        }
        .onAppear {
            permissions.refresh()
            permissions.detectReSign()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                permissions.refresh()
                permissions.detectReSign()
            }
        }
    }

    // MARK: - 复用组件

    private func sectionTitle(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline)
            Text(subtitle).font(.caption).foregroundColor(.secondary)
        }
    }

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double? = nil,
        format: @escaping (Double) -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value.wrappedValue))
                    .foregroundColor(.secondary)
                    .font(.caption)
            }
            if let step {
                Slider(value: value, in: range, step: step)
            } else {
                Slider(value: value, in: range)
            }
        }
    }

    private func privacyLine(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "checkmark.circle").foregroundColor(.green)
            Text(text).font(.caption)
        }
    }

    private func themeColor(_ theme: ThemeID) -> Color {
        switch theme {
        case .floral: return Color(red: 0.96, green: 0.72, blue: 0.78)
        case .koi: return Color(red: 0.90, green: 0.62, blue: 0.30)
        case .vine: return Color(red: 0.48, green: 0.70, blue: 0.50)
        case .firefly: return Color(red: 0.98, green: 0.80, blue: 0.42)
        case .snowtrace: return Color(red: 0.86, green: 0.92, blue: 0.98)
        }
    }
}

/// 单条提醒：字段编辑直接作用于按 id 生成的绑定；删除走外部延后闭包。
private struct ReminderRow: View {
    @Binding var task: ReminderTask
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: task.symbol)
                TextField("提醒名称", text: $task.name)
                    .textFieldStyle(.roundedBorder)
                Toggle("", isOn: $task.isEnabled)
                    .labelsHidden()
            }
            HStack {
                Picker("频度", selection: $task.intervalMinutes) {
                    Text("15 分钟").tag(15)
                    Text("30 分钟").tag(30)
                    Text("45 分钟").tag(45)
                    Text("60 分钟").tag(60)
                    Text("90 分钟").tag(90)
                }
                .pickerStyle(.menu)
                Toggle("提示音", isOn: $task.playsSound)
                Spacer()
                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Label("删除", systemImage: "trash")
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.06))
        .cornerRadius(8)
    }
}
