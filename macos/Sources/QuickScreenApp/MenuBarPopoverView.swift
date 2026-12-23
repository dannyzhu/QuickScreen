import AppKit
import QuickScreenKit
import QuickScreenSystem
import SwiftUI

struct MenuBarPopoverView: View {
    @Bindable var container: AppContainer
    @Environment(\.openWindow) private var openWindow
    @State private var pendingSwitchTarget: DiscoveredDevice? = nil
    @State private var showInlineQuickConnect = false
    @State private var quickConnectInput = ""

    private var castController: CastController { container.castController }
    private var discovery: DeviceDiscoveryRegistry { container.discovery }
    private var appVersionText: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    private var resolvedTargetDevice: DiscoveredDevice? {
        if container.isSelectedDeviceOffline {
            return nil
        }
        return container.selectedDevice
            ?? (container.selectedDeviceID == nil && discovery.devices.count == 1 ? discovery.devices.first : nil)
    }

    private var effectiveCapabilityDevice: DiscoveredDevice? {
        if let active = castController.activeTargetDevice {
            return discovery.resolveLockedDevice(id: active.id) ?? active
        }
        return resolvedTargetDevice
    }

    private var allowedExtendPresets: [VirtualDisplayPreset] {
        VirtualDisplayPreset.supportedPresets(for: effectiveCapabilityDevice)
    }

    private var allowedMirrorPresets: [MirrorResolutionPreset] {
        MirrorResolutionPreset.supportedPresets(for: effectiveCapabilityDevice)
    }

    private var resolvedQuickConnectEndpoint: ResolvedEndpoint? {
        try? QuickConnectResolver.resolve(quickConnectInput)
    }

    var body: some View {
        MenuBarSections {
            headerSection

            if let pendingCert = castController.pendingCertVerification {
                certVerificationBanner(pending: pendingCert)
            } else if let err = castController.lastError ?? container.uiAlertMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }

            if let switchTarget = pendingSwitchTarget {
                switchConfirmationBanner(target: switchTarget)
            }

            ReceiverQuickPanel(receiver: container.receiver) {
                container.showReceiver = true
                openWindow(id: "main")
                container.openMainWindow()
            }

            deviceQuickList

            Divider()

            quickControlsSection

            primaryActionSection

            if showInlineQuickConnect {
                inlineQuickConnectBar
            }

            Divider()
            footerActions
        }
        .onAppear {
            castController.clampPresets(for: effectiveCapabilityDevice)
        }
        .onChange(of: effectiveCapabilityDevice) { _, newDevice in
            castController.clampPresets(for: newDevice)
        }
    }

    @ViewBuilder
    private var headerSection: some View {
        switch castController.state {
        case .streaming(let session):
            HStack {
                Circle().fill(.green).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.device.roomName)
                        .font(.subheadline.weight(.semibold))
                    Text("\(session.mode.displayTitle) · 编码 \(Int(castController.telemetry.fps)) fps · RTT \(castController.telemetry.compactRttText)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("断开") {
                    pendingSwitchTarget = nil
                    Task { await container.disconnect() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
            }
        case .connecting(let device):
            HStack {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在连接…")
                        .font(.subheadline.weight(.semibold))
                    Text(device.roomName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") {
                    Task { await container.disconnect() }
                }
                .controlSize(.small)
            }
        case .pinRequired(let device, _):
            HStack {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("需要输入 PIN 码")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(device.roomName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("去输入") {
                    openWindow(id: "main")
                    container.openMainWindow()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        case .reconnectingGrace(let session, let remaining):
            HStack {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("保活重连中 (\(remaining)s)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(session.device.roomName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") {
                    Task { await container.disconnect() }
                }
                .controlSize(.small)
            }
        case .preempted(let by):
            HStack {
                Image(systemName: "person.2.wave.2")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已被 \(by) 接管")
                        .font(.subheadline.weight(.semibold))
                    Text("投屏已结束，声音已恢复")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("知道了") { castController.clearPreemptedNotice() }
                    .controlSize(.small)
            }
        case .idle:
            HStack {
                Image(systemName: "airplayvideo")
                    .foregroundStyle(.blue)
                Text("QuickScreen · 未投屏")
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }
        }
    }

    private func certVerificationBanner(pending: PendingCertVerification) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("电视 TLS 证书指纹已变更", systemImage: "exclamationmark.shield.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
            Text("请核对「\(pending.device.roomName)」电视端显示的 SHA-256 指纹：")
                .font(.caption2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text("上次：\(TrustedDeviceCertStore.formatFingerprint(pending.expectedFingerprint))")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text("当前：\(TrustedDeviceCertStore.formatFingerprint(pending.actualFingerprint))")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

            HStack(spacing: 6) {
                Button("取消") {
                    castController.dismissCertVerification()
                }
                .controlSize(.small)
                Spacer()
                Button("已核对电视指纹，重新信任并连接") {
                    Task { await castController.confirmRetrustAndReconnect() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
            }
        }
        .padding(8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private func switchConfirmationBanner(target: DiscoveredDevice) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("当前正在投屏到「\(activeRoomName ?? "其他电视")」，是否断开并切换到「\(target.roomName)」？")
                .font(.caption)
            HStack {
                Spacer()
                Button("取消") {
                    pendingSwitchTarget = nil
                }
                .controlSize(.small)
                Button("确认切换") {
                    let chosen = target
                    pendingSwitchTarget = nil
                    initiateConnection(to: chosen)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private var activeRoomName: String? {
        switch castController.state {
        case .streaming(let s), .reconnectingGrace(let s, _):
            return s.device.roomName
        case .connecting(let d), .pinRequired(let d, _):
            return d.roomName
        default:
            return nil
        }
    }

    private var activeDeviceID: String? {
        switch castController.state {
        case .streaming(let s), .reconnectingGrace(let s, _):
            return s.device.id
        case .connecting(let d), .pinRequired(let d, _):
            return d.id
        default:
            return nil
        }
    }

    private var deviceQuickList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("局域网可用电视")
                .font(.caption)
                .foregroundStyle(.secondary)

            if discovery.devices.isEmpty && discovery.offlineFavorites.isEmpty {
                Text("正在发现局域网设备…")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 6)
            } else {
                if !discovery.devices.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(discovery.devices.prefix(5)) { device in
                            let isSelected = resolvedTargetDevice?.id == device.id
                            let isLockedBusy = device.isBusy && device.preemptionPolicy == .firstLocked && activeDeviceID != device.id

                            HStack(spacing: 8) {
                                Button {
                                    container.uiAlertMessage = nil
                                    container.selectedDeviceID = device.id
                                    castController.clampPresets(for: device)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: discovery.isFavorite(device.id) ? "star.fill" : (isSelected ? "checkmark.circle.fill" : "tv"))
                                            .font(.caption)
                                            .foregroundStyle(
                                                discovery.isFavorite(device.id)
                                                    ? .yellow
                                                    : (isSelected ? Color.accentColor : .blue)
                                            )
                                        Text(device.roomName)
                                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                            .lineLimit(1)
                                        Text(device.resolutionSpec.tierBadge)
                                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(device.resolutionSpec.supports4K ? .green : .secondary)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(
                                                device.resolutionSpec.supports4K ? Color.green.opacity(0.15) : Color.secondary.opacity(0.14),
                                                in: RoundedRectangle(cornerRadius: 4)
                                            )
                                            .fixedSize()
                                        Spacer(minLength: 0)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if activeDeviceID == device.id {
                                    Text("投屏中")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.green)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.green.opacity(0.14), in: Capsule())
                                } else if isLockedBusy {
                                    Text("已锁定占用")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.red)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.red.opacity(0.12), in: Capsule())
                                } else if device.isBusy {
                                    Button("接管") {
                                        handleConnectAction(for: device)
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(.orange)
                                    .controlSize(.small)
                                } else {
                                    Button("连接") {
                                        handleConnectAction(for: device)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.vertical, 5)
                            .padding(.horizontal, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(
                                        isSelected
                                            ? Color.accentColor.opacity(0.5)
                                            : (isLockedBusy ? Color.red.opacity(0.28) : Color.blue.opacity(0.35)),
                                        lineWidth: 1
                                    )
                            )
                            .id("menu-online-\(device.id)")
                        }
                    }
                }

                if !discovery.offlineFavorites.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(discovery.offlineFavorites.prefix(2)) { fav in
                            HStack(spacing: 8) {
                                Image(systemName: "tv.slash")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(fav.roomName)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Text(fav.resolutionSpec.tierBadge)
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                                    .fixedSize()
                                Spacer()
                                Button("重试") {
                                    handleConnectAction(for: fav.toDiscoveredDevice())
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 8)
                            .id("menu-offline-\(fav.id)")
                        }
                    }
                }
            }
        }
    }

    private func handleConnectAction(for device: DiscoveredDevice) {
        guard activeDeviceID != device.id else { return }
        if castController.isCasting {
            // Confirm before interrupting an active cast session!
            pendingSwitchTarget = device
        } else {
            initiateConnection(to: device)
        }
    }

    private func initiateConnection(to device: DiscoveredDevice) {
        container.selectedDeviceID = device.id
        castController.clampPresets(for: device)
        if castController.selectedMode == .appWindow && castController.selectedWindow == nil {
            container.openWindowPicker(autoStartCast: true, targetDeviceID: device.id)
            openWindow(id: "main")
            container.openMainWindow()
        } else {
            Task {
                await container.connect(to: device)
                if case .pinRequired = castController.state {
                    openWindow(id: "main")
                    container.openMainWindow()
                }
            }
        }
    }

    private var quickControlsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("模式", selection: Binding(
                get: { castController.selectedMode },
                set: { mode in
                    if mode == .appWindow && castController.selectedWindow == nil {
                        if castController.isCasting {
                            // Do NOT mutate selectedMode before user picks a window
                            container.openWindowPicker(
                                autoStartCast: false,
                                targetDeviceID: activeDeviceID ?? container.selectedDeviceID,
                                switchActiveSession: true
                            )
                            openWindow(id: "main")
                            container.openMainWindow()
                        } else {
                            castController.selectedMode = .appWindow
                            Task {
                                await castController.switchMode(to: .appWindow)
                                await castController.refreshShareableWindows()
                            }
                        }
                    } else {
                        Task { await castController.switchMode(to: mode) }
                    }
                }
            )) {
                Text("镜像").tag(CastMode.mirror)
                Text("扩展副屏").tag(CastMode.extend)
                Text("应用窗口").tag(CastMode.appWindow)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            RemoteDisplayPicker(controller: castController).controlSize(.small)
            if castController.selectedMode == .extend {
                if let state = castController.remoteDisplay, state.current == nil {
                    EmptyView()
                } else if let device = effectiveCapabilityDevice, castController.desktopFit(for: device) != nil,
                   let target = castController.remoteDisplay?.current ?? device.displayHint {
                    DesktopFitControls(controller: castController, device: device, target: target, compact: true)
                } else {
                    Picker("副屏清晰度", selection: Binding(
                        get: { castController.selectedPreset.clamped(to: effectiveCapabilityDevice) },
                        set: { preset in
                            let clamped = preset.clamped(to: effectiveCapabilityDevice)
                            Task { await castController.updateExtendPreset(to: clamped) }
                        }
                    )) {
                        ForEach(allowedExtendPresets) { preset in
                            Text(preset.displayTitle).tag(preset)
                        }
                    }
                    .controlSize(.small)
                    .disabled(allowedExtendPresets.count <= 1)

                    if let spec = effectiveCapabilityDevice?.resolutionSpec, allowedExtendPresets.count <= 1 {
                        Text("当前电视最高支持 \(spec.dimensionsText)，已自动限制清晰度上限以避免浪费带宽。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if castController.selectedMode == .mirror {
                Picker("画面比例", selection: Binding(
                    get: { castController.mirrorAspectMode },
                    set: { ratio in Task { await castController.updateMirrorAspectMode(to: ratio) } }
                )) {
                    ForEach(MirrorAspectMode.allCases, id: \.self) { ratio in
                        Text(ratio.displayTitle).tag(ratio)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()

                if allowedMirrorPresets.count > 1 {
                    Picker("清晰度", selection: Binding(
                        get: { castController.mirrorResolutionPreset.clamped(to: effectiveCapabilityDevice) },
                        set: { preset in
                            let clamped = preset.clamped(to: effectiveCapabilityDevice)
                            Task { await castController.updateMirrorResolutionPreset(to: clamped) }
                        }
                    )) {
                        ForEach(allowedMirrorPresets) { preset in
                            Text(preset.displayTitle).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                } else if let spec = effectiveCapabilityDevice?.resolutionSpec {
                    Text("清晰度上限：\(spec.compactLabel)（已匹配目标电视分辨率，避免浪费带宽）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if castController.mirrorAspectMode == .fit16x9 {
                    Text("电脑将临时切为 16:9（无拉伸），断开自动恢复")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if castController.selectedMode == .appWindow {
                HStack(spacing: 6) {
                    Picker("共享窗口", selection: Binding<UInt32?>(
                        get: { castController.selectedWindowID },
                        set: { newID in
                            if let newID,
                               let win = castController.shareableWindows.first(where: { $0.id == newID }) {
                                Task { await castController.selectShareableWindow(win) }
                            }
                        }
                    )) {
                        Text("选择应用窗口…").tag(Optional<UInt32>.none)
                        ForEach(castController.shareableWindows) { win in
                            Text("\(win.appName) — \(win.displayTitle)")
                                .tag(Optional(win.id))
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)

                    Button {
                        Task { await castController.refreshShareableWindows() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("刷新可共享应用窗口列表")
                }
                .onAppear {
                    if castController.shareableWindows.isEmpty {
                        Task { await castController.refreshShareableWindows() }
                    }
                }

                if allowedMirrorPresets.count > 1 {
                    Picker("清晰度", selection: Binding(
                        get: { castController.windowResolutionPreset.clamped(to: effectiveCapabilityDevice) },
                        set: { preset in
                            let clamped = preset.clamped(to: effectiveCapabilityDevice)
                            Task { await castController.updateWindowResolutionPreset(to: clamped) }
                        }
                    )) {
                        ForEach(allowedMirrorPresets) { preset in
                            Text(preset.displayTitle).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                } else if let spec = effectiveCapabilityDevice?.resolutionSpec {
                    Text("清晰度上限：\(spec.compactLabel)（已匹配目标电视分辨率，避免浪费带宽）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Picker("画质", selection: Binding(
                get: { castController.qualityTier },
                set: { tier in castController.updateQualityTier(to: tier) }
            )) {
                ForEach(StreamQualityTier.allCases) { tier in
                    Text(tier.displayTitle).tag(tier)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)

            Toggle("声音通过电视播放", isOn: Binding(
                get: { castController.audioToTVEnabled },
                set: { enabled in Task { await castController.setAudioToTV(enabled) } }
            ))
            .font(.caption)

            if castController.audioToTVEnabled {
                DirectAudioQualityPicker(controller: castController)
            }

            Text(menuBarAudioStatusText)
                .font(.caption2)
                .foregroundStyle(menuBarAudioStatusColor)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var menuBarAudioStatusColor: Color {
        if castController.isCasting {
            switch castController.audioShareStatus {
            case .videoOnlySilent:
                return .orange
            case .waitingForAppAudio:
                return .blue
            default:
                return .secondary
            }
        }
        return .secondary
    }

    private var menuBarAudioStatusText: String {
        if castController.isCasting {
            switch castController.audioShareStatus {
            case .off:
                return "仅共享画面（声音留在 Mac 本机）"
            case .systemAudioActive(let localMuted):
                return localMuted ? "正在转发系统声音（本机已静音）" : "正在转发系统声音（双端同时发声）"
            case .appAudioActive(let appName, let localMuted):
                return localMuted
                    ? "画面仅此窗口，正在转发「\(appName)」整应用声音（已静音本机）"
                    : "画面仅此窗口，正在转发「\(appName)」整应用声音（双端发声）"
            case .waitingForAppAudio(let appName):
                return "等待「\(appName)」发声后接入应用音频（不采集桌面其他声音）"
            case .videoOnlySilent:
                return "仅共享画面（音频捕获未启用，无音频发送）"
            }
        }
        if !castController.audioToTVEnabled {
            return "仅共享画面（声音留在 Mac 本机）"
        }
        if castController.selectedMode == .appWindow {
            return "画面仅此窗口，声音来自所选整个应用"
        }
        return castController.dualAudioEnabled ? "电脑与电视同时发声" : "投屏时自动静音本机扬声器"
    }

    @ViewBuilder
    private var primaryActionSection: some View {
        switch castController.state {
        case .streaming(let session), .reconnectingGrace(let session, _):
            Button {
                pendingSwitchTarget = nil
                Task { await container.disconnect() }
            } label: {
                Label("断开连接 · \(session.device.roomName)", systemImage: "stop.circle.fill")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)

        case .connecting(let device):
            Button {
                pendingSwitchTarget = nil
                Task { await container.disconnect() }
            } label: {
                Text("正在连接 \(device.roomName)…（取消）")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)

        case .pinRequired(let device, _):
            Button {
                openWindow(id: "main")
                container.openMainWindow()
            } label: {
                Text("前往主窗口输入 PIN 码（\(device.roomName)）")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.large)

        case .idle, .preempted:
            if container.isSelectedDeviceOffline {
                Button {} label: {
                    Text("所选电视已离线，请重新选择")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(true)
            } else if let target = resolvedTargetDevice {
                if target.isBusy && target.preemptionPolicy == .firstLocked {
                    Button {} label: {
                        Text("电视已锁定占用")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(true)
                } else if target.isBusy {
                    Button {
                        handleConnectAction(for: target)
                    } label: {
                        Label("连接并接管 · \(target.roomName)", systemImage: "airplayvideo")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.large)
                } else {
                    Button {
                        handleConnectAction(for: target)
                    } label: {
                        Label("连接并投屏 · \(target.roomName)", systemImage: "airplayvideo")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            } else if discovery.devices.isEmpty {
                Button {
                    showInlineQuickConnect.toggle()
                } label: {
                    Label("输入快连码 / IP 连接…", systemImage: "network")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                Button {} label: {
                    Text("请先选择上方目标电视")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(true)
            }
        }
    }

    private var inlineQuickConnectBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("000-5CC 或 127.0.0.1:9870", text: $quickConnectInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .onSubmit {
                        submitInlineQuickConnect()
                    }

                Button("连接") {
                    submitInlineQuickConnect()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(resolvedQuickConnectEndpoint == nil)
            }

            if let ep = resolvedQuickConnectEndpoint {
                Text("目标：\(ep.host):\(String(ep.port))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.green)
            } else if !quickConnectInput.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("请输入有效的 6 位快连码或 IP[:Port]")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func submitInlineQuickConnect() {
        guard resolvedQuickConnectEndpoint != nil else { return }
        let target = quickConnectInput
        quickConnectInput = ""
        showInlineQuickConnect = false
        Task {
            await container.connectUsingQuickCodeOrAddress(target)
            if case .pinRequired = castController.state {
                openWindow(id: "main")
                container.openMainWindow()
            } else if container.showWindowPickerSheet {
                openWindow(id: "main")
                container.openMainWindow()
            }
        }
    }

    private var footerActions: some View {
        HStack(spacing: 10) {
            Button("快连码") {
                showInlineQuickConnect.toggle()
            }
            .font(.caption)
            .foregroundStyle(showInlineQuickConnect ? Color.accentColor : Color.primary)

            Button("打开主窗口") {
                container.showReceiver = false
                openWindow(id: "main")
                container.openMainWindow()
            }
            .font(.caption)

            Spacer()

            if container.updates.available != nil {
                Button("有更新") {
                    openWindow(id: "main")
                    container.openMainWindow()
                    container.updates.presented = true
                }.font(.caption.bold()).foregroundStyle(Color.accentColor)
            } else {
                Text("v\(appVersionText)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            Button("退出") {
                NSApp.terminate(nil)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
    }
}

struct MenuBarSections<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(14)
            .frame(width: 330)
            // MenuBarExtra can propose the previous window height when controls expand.
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct ReceiverQuickPanel: View {
    @Bindable var receiver: DesktopReceiver
    let openSettings: () -> Void
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var statusText: String {
        receiver.requested ? receiver.session.status : "已关闭"
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "display.and.arrow.down")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                        Text("接收投屏").font(.subheadline.weight(.semibold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: expanded)
                        Spacer(minLength: 4)
                        if receiver.requested {
                            Circle().fill(receiver.enabled ? Color.green : .orange)
                                .frame(width: 6, height: 6)
                        }
                        Text(statusText)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("接收投屏")
                .accessibilityValue(statusText + (expanded ? "，已展开" : "，已收起"))
                .help(statusText + (expanded ? " · 收起接收选项" : " · 展开接收选项"))

                Toggle("允许接收投屏", isOn: $receiver.requested)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .help("允许接收投屏")
            }
            if let error = receiver.errorMessage ?? (receiver.session.service.configurationInvalid ? receiver.status : nil) {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if expanded {
                HStack(spacing: 3) {
                    modeButton(.window, "窗口", "macwindow")
                    modeButton(.fullscreen, "全屏", "arrow.up.left.and.arrow.down.right")
                    modeButton(.pip, "画中画", "pip")
                }
                .padding(3)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("窗口显示方式")
                .disabled(receiver.session.service.configurationInvalid)
                HStack {
                    Toggle("显示待机画面", isOn: $receiver.showStandby)
                    Spacer()
                    Toggle("始终置顶", isOn: $receiver.alwaysOnTop)
                }
                .font(.subheadline)
                .toggleStyle(.checkbox)
                .disabled(receiver.session.service.configurationInvalid)
                Divider()
                HStack {
                    Button(action: openSettings) {
                        Label("接收设置", systemImage: "gearshape")
                    }
                    Spacer()
                    if let window = receiver.session.display.window {
                        Button {
                            NSApp.activate(ignoringOtherApps: true)
                            window.makeKeyAndOrderFront(nil)
                        } label: {
                            Label("前往接收画面", systemImage: "arrow.up.right.square")
                        }
                    }
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
                .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.accentColor.opacity(expanded ? 0.08 : 0.055),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(expanded ? 0.20 : 0.11))
                .allowsHitTesting(false)
        }
    }

    private func modeButton(_ mode: MacReceiver.DisplayMode, _ name: String, _ symbol: String) -> some View {
        let selected = receiver.preferredDisplayMode == mode
        return Button {
            receiver.preferredDisplayMode = mode
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                Text(name)
            }
            .font(.subheadline.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.white : .primary)
            .frame(maxWidth: .infinity, minHeight: 26)
            .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
