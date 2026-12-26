import SwiftUI

@main
struct PodPulseApp: App {
    @StateObject private var vm = PodPulseViewModel()

    var body: some Scene {
        WindowGroup {
            MainConsoleView(vm: vm)
                .preferredColorScheme(.light)
                .background(HiddenVolumeBridgeView(controller: vm.phoneMute))
        }
    }
}

// MARK: - Minimalist Light Hi-Fi Console

struct MainConsoleView: View {
    @ObservedObject var vm: PodPulseViewModel
    @StateObject private var broadcastTrigger = BroadcastTriggerController()
    @State private var showSettingsSheet = false
    @State private var showSingleSpeakers = false

    private let primaryPresets: [LatencyPreset] = [.extreme, .gaming, .balanced]

    // Strict Apple minimalist monochrome palette
    private let bgColor = Color(red: 0.96, green: 0.96, blue: 0.97)         // #F5F5F7
    private let cardColor = Color.white                                      // #FFFFFF
    private let inkPrimary = Color(red: 0.11, green: 0.11, blue: 0.12)      // #1D1D1F
    private let inkSecondary = Color(red: 0.43, green: 0.43, blue: 0.45)    // #6E6E73
    private let surfaceMuted = Color(red: 0.94, green: 0.94, blue: 0.96)    // #F0F0F5
    private let liveGreen = Color(red: 0.20, green: 0.78, blue: 0.35)       // #34C759

    var body: some View {
        ZStack {
            bgColor.ignoresSafeArea()

            // Mounted invisibly in window hierarchy so the single full-width button triggers native ReplayKit sheet
            SystemBroadcastPickerRepresentable(
                preferredExtensionBundleID: (Bundle.main.bundleIdentifier ?? "com.podpulse.app") + ".broadcast",
                showsMicrophoneButton: false,
                controller: broadcastTrigger
            )
            .frame(width: 44, height: 44)
            .opacity(0.01)
            .allowsHitTesting(false)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    topHeader
                    heroCastCard
                    volumeCard
                    latencyPickerCard
                    speakerListCard
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }

            if let toast = vm.toastMessage {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(inkPrimary.opacity(0.92))
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                        .padding(.bottom, 24)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(isPresented: $showSettingsSheet) {
            AdvancedSettingsSheet(vm: vm)
        }
    }

    // MARK: - Top Header

    private var topHeader: some View {
        HStack {
            Text("PodPulse")
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .foregroundStyle(inkPrimary)

            Spacer()

            Button {
                vm.haptic(.light)
                showSettingsSheet = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(inkPrimary)
                    .frame(width: 36, height: 36)
                    .background(cardColor)
                    .clipShape(Circle())
                    .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Hero Connection Card

    private var heroCastCard: some View {
        let active = vm.isBroadcastRunning

        return VStack(spacing: 18) {
            VStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(surfaceMuted)
                        .frame(width: 72, height: 72)

                    Image(systemName: vm.isStereoPairSelected ? "homepod.2.fill" : "homepod.fill")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(inkPrimary)
                }

                VStack(spacing: 4) {
                    Text(vm.activeTargetTitle)
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(inkPrimary)

                    Text(vm.activeTargetSubtitle)
                        .font(.caption)
                        .foregroundStyle(inkSecondary)
                        .lineLimit(1)
                }

                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(active ? liveGreen : inkSecondary.opacity(0.4))
                            .frame(width: 6, height: 6)
                        Text(active ? "低延迟播放中" : "已就绪")
                    }
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(surfaceMuted)
                    .foregroundStyle(inkPrimary)
                    .clipShape(Capsule())

                    Text("约 \(vm.estimatedLatencyMs) ms")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(surfaceMuted)
                        .foregroundStyle(inkSecondary)
                        .clipShape(Capsule())

                    if vm.isStereoPairSelected {
                        Text("立体声")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(surfaceMuted)
                            .foregroundStyle(inkSecondary)
                            .clipShape(Capsule())
                    }
                }
            }

            // Minimalist Audio Level Bar
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(surfaceMuted)
                    Capsule()
                        .fill(active ? inkPrimary : Color.black.opacity(0.12))
                        .frame(width: active ? max(10, geo.size.width * CGFloat(min(1.0, vm.telemetry.audioLevelLinear * 2.1))) : 10)
                        .animation(.easeOut(duration: 0.09), value: vm.telemetry.audioLevelLinear)
                }
            }
            .frame(height: 4)

            // Single Full-Width Primary Button (No extra side button!)
            Button {
                vm.prepareForGlobalBroadcast()
                broadcastTrigger.triggerBroadcastSheet()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: active ? "stop.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                    Text(active ? "停止或管理投射" : "开启低延迟音频")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(active ? surfaceMuted : inkPrimary)
                .foregroundStyle(active ? inkPrimary : .white)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!vm.hasTargetSelected)
            .opacity(vm.hasTargetSelected ? 1 : 0.4)
        }
        .padding(20)
        .background(cardColor)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.045), radius: 14, y: 4)
    }

    // MARK: - HomePod Volume Card

    private var volumeCard: some View {
        VStack(spacing: 10) {
            HStack {
                Text(vm.isStereoPairSelected ? "立体声音量" : "HomePod 音量")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(inkPrimary)
                Spacer()
                Text("\(Int(round(vm.volumePercent)))%")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(inkSecondary)
            }

            HStack(spacing: 12) {
                Image(systemName: "speaker.fill")
                    .font(.caption)
                    .foregroundStyle(inkSecondary.opacity(0.6))

                Slider(
                    value: Binding(
                        get: { vm.volumePercent },
                        set: { vm.applyVolume($0) }
                    ),
                    in: 0...100,
                    step: 1
                )
                .tint(inkPrimary)

                Image(systemName: "speaker.wave.3.fill")
                    .font(.caption)
                    .foregroundStyle(inkSecondary)
            }
        }
        .padding(16)
        .background(cardColor)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.04), radius: 12, y: 3)
    }

    // MARK: - 3-Tier Latency Selector

    private var latencyPickerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("延迟模式")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(inkPrimary)
                Spacer()
                Text("支持实时切换")
                    .font(.caption2)
                    .foregroundStyle(inkSecondary)
            }

            HStack(spacing: 8) {
                ForEach(primaryPresets) { preset in
                    let isSelected = vm.selectedPreset == preset
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            vm.applyPreset(preset)
                        }
                    } label: {
                        VStack(spacing: 4) {
                            Text(shortTitle(for: preset))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(isSelected ? .white : inkPrimary)
                            Text("~\(preset.estimatedEndToEndMs) ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(isSelected ? .white.opacity(0.75) : inkSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(isSelected ? inkPrimary : surfaceMuted)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(16)
        .background(cardColor)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.04), radius: 12, y: 3)
    }

    private func shortTitle(for preset: LatencyPreset) -> String {
        switch preset {
        case .extreme: return "极速"
        case .gaming: return "流畅"
        case .balanced: return "稳定"
        default: return preset.title
        }
    }

    // MARK: - Speaker & Stereo Pair Selector

    private var speakerListCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("输出扬声器")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(inkPrimary)

                Spacer()

                if !vm.discovery.stereoPairs.isEmpty && !vm.allSpeakers.isEmpty {
                    Button {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            showSingleSpeakers.toggle()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(showSingleSpeakers ? "收起单台" : "单台 (\(vm.allSpeakers.count))")
                            Image(systemName: showSingleSpeakers ? "chevron.up" : "chevron.down")
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(inkSecondary)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    vm.haptic(.light)
                    vm.discovery.startScanning()
                    vm.showToast("正在重新扫描局域网扬声器")
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(inkPrimary)
                        .frame(width: 28, height: 28)
                        .background(surfaceMuted)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }

            if !vm.discovery.stereoPairs.isEmpty {
                ForEach(vm.discovery.stereoPairs) { pair in
                    let isSelected = vm.selectedStereoPair?.id == pair.id
                    let leftName = vm.swapStereoChannels ? pair.right.name : pair.left.name
                    let rightName = vm.swapStereoChannels ? pair.left.name : pair.right.name

                    VStack(spacing: 10) {
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                vm.selectStereoPair(pair)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(isSelected ? inkPrimary : surfaceMuted)
                                        .frame(width: 40, height: 40)
                                    Image(systemName: "homepod.2.fill")
                                        .font(.system(size: 16))
                                        .foregroundStyle(isSelected ? .white : inkPrimary)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(pair.name) 立体声对")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(inkPrimary)
                                    Text("左 \(leftName)  ·  右 \(rightName)")
                                        .font(.caption2)
                                        .foregroundStyle(inkSecondary)
                                }

                                Spacer()

                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 20))
                                    .foregroundStyle(isSelected ? inkPrimary : Color.black.opacity(0.18))
                            }
                        }
                        .buttonStyle(.plain)

                        if isSelected {
                            VStack(spacing: 8) {
                                ZStack {
                                    HStack {
                                        Button {
                                            vm.testStereoChannel("L")
                                        } label: {
                                            HStack(spacing: 4) {
                                                Image(systemName: vm.testingChannel == "L" ? "speaker.wave.3.fill" : "speaker.wave.2")
                                                    .font(.system(size: 11, weight: .semibold))
                                                Text("测左 · \(leftName)")
                                                    .font(.caption2.weight(.semibold))
                                                    .lineLimit(1)
                                            }
                                            .foregroundStyle(vm.testingChannel == "L" ? .white : inkPrimary)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 6)
                                            .background(vm.testingChannel == "L" ? inkPrimary : cardColor)
                                            .clipShape(Capsule())
                                            .shadow(color: .black.opacity(0.05), radius: 4, y: 1)
                                        }
                                        .buttonStyle(.plain)

                                        Spacer()

                                        Button {
                                            vm.testStereoChannel("R")
                                        } label: {
                                            HStack(spacing: 4) {
                                                Text("测右 · \(rightName)")
                                                    .font(.caption2.weight(.semibold))
                                                    .lineLimit(1)
                                                Image(systemName: vm.testingChannel == "R" ? "speaker.wave.3.fill" : "speaker.wave.2")
                                                    .font(.system(size: 11, weight: .semibold))
                                            }
                                            .foregroundStyle(vm.testingChannel == "R" ? .white : inkPrimary)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 6)
                                            .background(vm.testingChannel == "R" ? inkPrimary : cardColor)
                                            .clipShape(Capsule())
                                            .shadow(color: .black.opacity(0.05), radius: 4, y: 1)
                                        }
                                        .buttonStyle(.plain)
                                    }

                                    // Center-locked L/R swap pill — never shifts horizontally!
                                    Button {
                                        withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                            vm.toggleSwapStereoChannels()
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "arrow.left.arrow.right")
                                                .font(.system(size: 11, weight: .semibold))
                                            Text("互换")
                                                .font(.caption2.weight(.semibold))
                                        }
                                        .foregroundStyle(inkPrimary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(cardColor)
                                        .clipShape(Capsule())
                                        .shadow(color: .black.opacity(0.05), radius: 4, y: 1)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.top, 2)
                            }
                        }
                    }
                    .padding(12)
                    .background(isSelected ? surfaceMuted : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(isSelected ? Color.black.opacity(0.08) : Color.black.opacity(0.05), lineWidth: 1)
                    )
                }
            } else if vm.allSpeakers.count >= 2 {
                let leftCandidate = vm.allSpeakers[0]
                let rightCandidate = vm.allSpeakers[1]
                Button {
                    let pair = AirPlayStereoPair(
                        name: leftCandidate.name,
                        groupID: "manual-pair",
                        left: leftCandidate,
                        right: rightCandidate
                    )
                    vm.selectStereoPair(pair)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "homepod.2.fill")
                            .foregroundStyle(inkPrimary)
                        Text("一键组成双机立体声对")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(inkPrimary)
                        Spacer()
                        Image(systemName: "plus.circle.fill")
                            .foregroundStyle(inkPrimary)
                    }
                    .padding(12)
                    .background(surfaceMuted)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if vm.allSpeakers.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在搜索局域网内的 HomePod 2...")
                        .font(.caption)
                        .foregroundStyle(inkSecondary)
                    Spacer()
                }
                .padding(14)
                .background(surfaceMuted)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if vm.discovery.stereoPairs.isEmpty || showSingleSpeakers {
                VStack(spacing: 8) {
                    ForEach(vm.allSpeakers) { speaker in
                        let isSelected = !vm.isStereoPairSelected && vm.selectedSpeaker?.id == speaker.id
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                vm.selectSpeaker(speaker)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: speaker.isHomePod ? "homepod.fill" : "hifispeaker.fill")
                                    .font(.system(size: 17))
                                    .foregroundStyle(isSelected ? inkPrimary : inkSecondary)
                                    .frame(width: 28)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(speaker.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(inkPrimary)
                                        if let ch = speaker.channelBadge {
                                            Text(ch)
                                                .font(.caption2)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(surfaceMuted)
                                                .foregroundStyle(inkSecondary)
                                                .clipShape(Capsule())
                                        }
                                    }
                                    Text("\(speaker.friendlyModel) · \(speaker.host)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(inkSecondary)
                                }

                                Spacer()

                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 18))
                                    .foregroundStyle(isSelected ? inkPrimary : Color.black.opacity(0.18))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(isSelected ? surfaceMuted : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(16)
        .background(cardColor)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.04), radius: 12, y: 3)
    }
}

// MARK: - Minimalist Advanced Tuning Sheet

struct AdvancedSettingsSheet: View {
    @ObservedObject var vm: PodPulseViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var manualName = "HomePod 2"
    @State private var manualIP = ""
    @State private var manualPort = "7000"

    private let inkPrimary = Color(red: 0.11, green: 0.11, blue: 0.12)

    var body: some View {
        NavigationStack {
            Form {
                if vm.isStereoPairSelected {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("左右音箱同步对齐")
                                Spacer()
                                Text(trimDescription(Int(round(vm.rightChannelTrimMs))))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: Binding(
                                    get: { vm.rightChannelTrimMs },
                                    set: { vm.applyRightChannelTrim($0) }
                                ),
                                in: -25...25,
                                step: 1
                            )
                            .tint(inkPrimary)
                            Text("两台音箱有轻微回声感或不同步时可微调")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("立体声同步")
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("自定义延迟")
                            Spacer()
                            Text("约 \(vm.estimatedLatencyMs) ms")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { vm.customSyncOffsetMs },
                                set: { vm.applyCustomSyncOffset($0) }
                            ),
                            in: -165...250,
                            step: 5
                        )
                        .tint(inkPrimary)
                        Text("往左延迟更低，往右抗抖动更稳")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("声音延迟")
                }

                Section("手动连接扬声器") {
                    TextField("名称 (如 客厅 HomePod)", text: $manualName)
                    TextField("局域网 IP (如 192.168.1.88)", text: $manualIP)
                        .keyboardType(.decimalPad)
                    TextField("端口 (默认 7000)", text: $manualPort)
                        .keyboardType(.numberPad)
                    TextField("隔空播放密码 (无密码留默认 3939)", text: $vm.airPlayPin)
                        .onChange(of: vm.airPlayPin) { _ in vm.persistSettings() }

                    Button("添加并选中") {
                        let p = UInt16(manualPort) ?? 7000
                        vm.addManualSpeaker(name: manualName, host: manualIP, port: p)
                        manualIP = ""
                        dismiss()
                    }
                    .foregroundStyle(inkPrimary)
                    .disabled(manualIP.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                Section("连接状态") {
                    LabeledContent("输入采样率", value: String(format: "%.1f kHz", vm.telemetry.inputSampleRate / 1000.0))
                    LabeledContent("传输速率", value: String(format: "%.1f pkt/s", vm.telemetry.packetsPerSecond))
                    LabeledContent("网络延迟", value: vm.telemetry.feedbackRTTMs > 0 ? String(format: "%.1f ms", vm.telemetry.feedbackRTTMs) : "--")
                    LabeledContent("丢包补发 / 缓冲", value: "\(vm.telemetry.retransmitRequests) 次 / \(vm.telemetry.bufferedPackets) 包")
                    LabeledContent("欠载 / 溢出", value: "\(vm.telemetry.underrunPackets) / \(vm.telemetry.droppedOverflowPackets)")
                    Button("复制运行日志") {
                        vm.copyLogsToClipboard()
                    }
                    .foregroundStyle(inkPrimary)
                }
            }
            .navigationTitle("更多设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(inkPrimary)
                }
            }
        }
        .preferredColorScheme(.light)
    }

    private func trimDescription(_ ms: Int) -> String {
        if ms == 0 { return "默认对齐 (0 ms)" }
        return ms > 0 ? "右音箱延后 +\(ms) ms" : "右音箱提前 \(ms) ms"
    }
}
