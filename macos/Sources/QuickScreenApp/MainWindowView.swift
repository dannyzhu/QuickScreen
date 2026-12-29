import AppKit
import QuickScreenKit
import QuickScreenSystem
import SwiftUI

struct MainWindowView: View {
    @Bindable var container: AppContainer
    private static let logDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/QuickScreen", isDirectory: true)
    private static let marker = logDirectory.appendingPathComponent("performance.enabled")

    private var uses4K: Bool {
        switch castController.selectedMode {
        case .extend:
            if let device = effectiveCapabilityDevice, let fit = castController.desktopFit(for: device) {
                return min(fit.width, fit.height) > 1080
            }
            return presetBinding.wrappedValue.pixelWidth > 1920
        case .mirror: return mirrorResolutionBinding.wrappedValue != .hd1080p
        default: return windowResolutionBinding.wrappedValue != .hd1080p
        }
    }

    @State private var logging = FileManager.default.fileExists(atPath: MainWindowView.marker.path)

    private func changeLogging(_ enabled: Bool) {
        do {
            if enabled {
                try FileManager.default.createDirectory(at: Self.logDirectory, withIntermediateDirectories: true)
                try Data().write(to: Self.marker, options: .atomic)
            } else if FileManager.default.fileExists(atPath: Self.marker.path) {
                try FileManager.default.removeItem(at: Self.marker)
            }
            logging = enabled
        } catch {
            container.uiAlertMessage = "无法更改诊断日志设置。\(error.localizedDescription)"
        }
    }

    private func openLogs() {
        do {
            try FileManager.default.createDirectory(at: Self.logDirectory, withIntermediateDirectories: true)
            if !NSWorkspace.shared.open(Self.logDirectory) {
                container.uiAlertMessage = "无法打开诊断日志目录"
            }
        } catch {
            container.uiAlertMessage = error.localizedDescription
        }
    }

    @State private var pinDigits: String = ""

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

    var body: some View {
        VStack(spacing: 0) {
            Picker("工作模式", selection: $container.showReceiver) {
                Label("发送", systemImage: "airplayvideo").tag(false)
                Label(container.receiver.enabled ? "接收 · 运行中" : "接收", systemImage: "display").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 240).padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) {
                Button {
                    container.updates.presented = true
                } label: {
                    Label(container.updates.available.map { "发现新版本 v" + $0.version } ?? "软件更新",
                          systemImage: "arrow.down.circle")
                }.buttonStyle(.link).padding(.trailing, 16)
            }
            .sheet(isPresented: Bindable(container.updates).projectedValue.presented) {
                UpdateSheet(model: container.updates, container: container)
            }
            Divider()
            if container.showReceiver {
                DesktopReceiverView(receiver: container.receiver)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    deviceListPane.frame(width: 340)
                    Divider()
                    ScrollView { controlPanelPane }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(width: 780, height: 650)
        .sheet(isPresented: Bindable(container.sender).projectedValue.showDetails) {
            SenderDetails(tools: container.sender, controller: castController)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            container.sender.invalidate()
        }
        .onChange(of: container.selectedDevice) { _, target in
            container.sender.refreshTarget(target)
        }
        .sheet(isPresented: $container.showQuickConnectSheet) {
            QuickConnectSheet(container: container)
        }
        .sheet(isPresented: $container.showWindowPickerSheet) {
            WindowPickerSheet(container: container)
        }
        .sheet(isPresented: pinSheetBinding) {
            PinChallengeSheet(
                castController: castController,
                pinDigits: $pinDigits
            )
        }
        .sheet(item: certVerificationBinding) { pending in
            CertVerificationSheet(
                pending: pending,
                onCancel: { castController.dismissCertVerification() },
                onConfirm: { Task { await castController.confirmRetrustAndReconnect() } }
            )
        }
        .onAppear {
            container.refreshPermissions()
            castController.refreshPhysicalDisplays()
            castController.clampPresets(for: effectiveCapabilityDevice)
            if container.hasScreenRecordingPermission {
                Task { await castController.refreshShareableWindows() }
            }
        }
        .onChange(of: effectiveCapabilityDevice) { _, newDevice in
            castController.clampPresets(for: newDevice)
        }
    }

    private var certVerificationBinding: Binding<PendingCertVerification?> {
        Binding(
            get: { castController.pendingCertVerification },
            set: { newValue in
                if newValue == nil {
                    castController.dismissCertVerification()
                }
            }
        )
    }

    private var pinSheetBinding: Binding<Bool> {
        Binding(
            get: {
                if case .pinRequired = castController.state { return true }
                return false
            },
            set: { isPresented in
                if !isPresented {
                    pinDigits = ""
                    Task { await castController.cancelPinEntry() }
                }
            }
        )
    }

    // MARK: - Left Device List Pane

    private var deviceListPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("局域网电视")
                        .font(.headline)
                    Text(discovery.isScanning ? "正在扫描 _quickscreen._tcp…" : "发现已暂停")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    container.showQuickConnectSheet = true
                } label: {
                    Label("快连码 / IP", systemImage: "number.square")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 4)

            if !container.hasScreenRecordingPermission {
                permissionBanner
                    .padding(.horizontal, 16)
            }

            if discovery.devices.isEmpty && discovery.offlineFavorites.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tv.and.mediabox")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("尚未发现局域网 QuickScreen 电视")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("请确保电视与 Mac 处于同一局域网并已允许「本地网络」访问，或点击右上角输入 6 位快连码 / IP 直连。")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        if !discovery.devices.isEmpty {
                            VStack(spacing: 10) {
                                ForEach(discovery.devices) { device in
                                    DeviceCardRow(
                                        device: device,
                                        isSelected: resolvedTargetDevice?.id == device.id,
                                        isFavorite: discovery.isFavorite(device.id),
                                        isActiveTarget: activeDeviceID == device.id,
                                        onSelect: {
                                            container.uiAlertMessage = nil
                                            container.selectedDeviceID = device.id
                                        },
                                        onToggleFavorite: { discovery.toggleFavorite(deviceID: device.id) }
                                    )
                                    .contextMenu {
                                        Button("复制地址") {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString("\(device.host):\(device.port)", forType: .string)
                                        }
                                        if let code = device.quickConnectCode {
                                            Button("复制快连码") {
                                                NSPasteboard.general.clearContents()
                                                NSPasteboard.general.setString(code, forType: .string)
                                            }
                                        }
                                        Button("打开设备管理页面") {
                                            Task { await container.openManagement(device) }
                                        }.disabled(device.webPort == nil)
                                        Divider()
                                        Button("检测与设备偏好") {
                                            container.selectedDeviceID = device.id
                                            container.sender.showDetails = true
                                        }
                                        .disabled(castController.activeTargetDevice != nil)
                                    }
                                    .id("online-\(device.id)")
                                }
                            }
                        }

                        if !discovery.offlineFavorites.isEmpty {
                            VStack(spacing: 10) {
                                HStack {
                                    Text("离线收藏")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                .padding(.top, 6)

                                ForEach(discovery.offlineFavorites) { fav in
                                    OfflineFavoriteRow(
                                        record: fav,
                                        onRetry: {
                                            container.uiAlertMessage = nil
                                            let retryDevice = fav.toDiscoveredDevice()
                                            castController.clampPresets(for: retryDevice)
                                            if castController.selectedMode == .appWindow && castController.selectedWindow == nil {
                                                container.selectedDeviceID = fav.id
                                                container.openWindowPicker(autoStartCast: true, targetDeviceID: fav.id)
                                            } else {
                                                Task { await container.connect(to: retryDevice) }
                                            }
                                        },
                                        onUnfavorite: { discovery.toggleFavorite(deviceID: fav.id) }
                                    )
                                    .id("offline-\(fav.id)")
                                }
                            }
                        }
                    }
                    .padding(.top, 8)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("需要「屏幕录制」权限", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
            Text("• 屏幕录制：用于捕获镜像、扩展副屏或应用窗口画面\n• 系统音频：转发声音至电视；若拒绝录音权限将「仅共享画面」\n• 本地网络：用于自动发现局域网电视")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("申请录屏权限") {
                    container.requestScreenRecording()
                }
                .font(.caption2)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("重新检测") {
                    container.refreshPermissions()
                }
                .font(.caption2)
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Text("已开启仍提示？请按 ⌘Q 完全退出并重新打开 QuickScreen。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Right Cast Control Panel

    private var controlPanelPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            statusHeaderBanner
            if let target = effectiveCapabilityDevice {
                SenderSummary(container: container, device: target)
            }

            GroupBox("投屏模式") {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("模式", selection: modeBinding) {
                        ForEach(CastMode.allCases, id: \.self) { mode in
                            Text(mode.displayTitle).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    RemoteDisplayPicker(controller: castController)
                    switch castController.selectedMode {
                    case .extend:
                        if let state = castController.remoteDisplay, state.current == nil {
                            EmptyView()
                        } else if let device = effectiveCapabilityDevice, castController.desktopFit(for: device) != nil,
                           let target = castController.remoteDisplay?.current ?? device.displayHint {
                            DesktopFitControls(controller: castController, device: device, target: target, compact: false)
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("虚拟副屏清晰度")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Picker("分辨率", selection: presetBinding) {
                                    ForEach(allowedExtendPresets) { preset in
                                        Text(preset.displayTitle).tag(preset)
                                    }
                                }
                                .labelsHidden()
                                .disabled(allowedExtendPresets.count <= 1)
                                if let spec = effectiveCapabilityDevice?.screenSpec, allowedExtendPresets.count <= 1 {
                                    Text("当前电视最高支持 \(spec.dimensionsText)，已自动限制清晰度上限以避免浪费带宽。")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                } else {
                                    Text("4K HiDPI 以 2× Retina 渲染并输出 4K 画面，文字锐利、字号适中；4K 原生 1:1 视野最大但界面偏小。")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    case .mirror:
                        VStack(alignment: .leading, spacing: 8) {
                            if castController.physicalDisplays.count >= 2 || castController.isSelectedMirrorDisplayMissing {
                                Text("源显示器")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Picker("源显示器", selection: mirrorDisplayBinding) {
                                    if castController.isSelectedMirrorDisplayMissing,
                                       let missingID = castController.selectedMirrorDisplayID {
                                        Text("已断开的显示器 (ID \(String(missingID)))")
                                            .tag(Optional(missingID))
                                    }
                                    ForEach(castController.physicalDisplays) { disp in
                                        Text("\(disp.name) (\(String(disp.width))×\(String(disp.height)))")
                                            .tag(Optional(disp.id))
                                    }
                                }
                                .labelsHidden()
                            }
                            if castController.isSelectedMirrorDisplayMissing {
                                Label("原显示器已断开，请重新选择", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                            Picker("画面比例", selection: mirrorAspectBinding) {
                                ForEach(MirrorAspectMode.allCases, id: \.self) { ratio in
                                    Text(ratio.displayTitle).tag(ratio)
                                }
                            }
                            .pickerStyle(.segmented)
                            if allowedMirrorPresets.count > 1 {
                                Picker("镜像清晰度", selection: mirrorResolutionBinding) {
                                    ForEach(allowedMirrorPresets) { preset in
                                        Text(preset.displayTitle).tag(preset)
                                    }
                                }
                                .pickerStyle(.segmented)
                            } else if let spec = effectiveCapabilityDevice?.screenSpec {
                                Text("清晰度上限：\(spec.compactLabel)（已匹配目标电视分辨率，避免浪费带宽）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text(
                                castController.mirrorAspectMode == .fit16x9
                                    ? "临时切换为 16:9，最高 4K，断开后自动恢复。更高分辨率请选保持原屏比例。"
                                    : "电脑屏幕保持原分辨率不变，电视端等比居中显示（左右留窄黑边），画面零拉伸。"
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    case .appWindow:
                        VStack(alignment: .leading, spacing: 8) {
                            appWindowSummarySection
                            if allowedMirrorPresets.count > 1 {
                                Picker("窗口清晰度", selection: windowResolutionBinding) {
                                    ForEach(allowedMirrorPresets) { preset in
                                        Text(preset.displayTitle).tag(preset)
                                    }
                                }
                                .pickerStyle(.segmented)
                            } else if let spec = effectiveCapabilityDevice?.screenSpec {
                                Text("清晰度上限：\(spec.compactLabel)（已匹配目标电视分辨率，避免浪费带宽）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    Picker("软编帧率", selection: Bindable(container.sender).projectedValue.fixedFPS) {
                        Text("自动").tag(0)
                        ForEach([15, 20, 24, 30], id: \.self) { fps in
                            Text("\(fps) fps").tag(fps)
                        }
                    }
                    .pickerStyle(.segmented)
                    if container.sender.fixedFPS != 0 {
                        Text("固定目标受信号源和电脑性能限制，硬编不受影响。")
                            .font(.caption2).foregroundStyle(.secondary)
                    }

                    if uses4K {
                        VStack(alignment: .leading, spacing: 3) {
                            Toggle("软编时自动调整分辨率", isOn: Bindable(container.sender).projectedValue.automatic)
                                .toggleStyle(.checkbox)
                            Text(container.sender.automatic
                                 ? "持续过载时可按原比例降至短边 1080 像素，桌面布局保持不变。"
                                 : "保留所选分辨率，自动模式可降低帧率。")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 4) {
                        Picker("画质档位", selection: qualityTierBinding) {
                            ForEach(StreamQualityTier.allCases) { tier in
                                Text(tier.displayTitle).tag(tier)
                            }
                        }
                        .pickerStyle(.segmented)
                        let qualitySpec = effectiveCapabilityDevice.map { device in
                            if castController.selectedMode == .extend,
                               let fit = castController.desktopFit(for: device) {
                                return DeviceResolutionSpec(width: fit.width, height: fit.height)
                            }
                            return device.screenSpec
                        }
                        Text(
                            castController.qualityTier.detailDescription(
                                maxWidth: qualitySpec?.width ?? 3840,
                                maxHeight: qualitySpec?.height ?? 2160
                            )
                        )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)
            }

            GroupBox("音频路由") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("声音通过 QuickScreen 播放", isOn: audioToTvBinding)
                    Text(audioRoutingDescription)
                        .font(.caption)
                        .foregroundStyle(audioRoutingForegroundStyle)
                    if castController.audioToTVEnabled {
                        DirectAudioQualityPicker(controller: castController)
                        Toggle("电脑与电视同时发声（高级）", isOn: dualAudioBinding)
                            .font(.caption)
                    }
                }
                .padding(.vertical, 4)
            }

            if let errorMsg = container.uiAlertMessage ?? castController.lastError {
                Label(errorMsg, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }

            Spacer(minLength: 4)

            HStack {
                Spacer(minLength: 0)
                primaryActionButton
                Spacer(minLength: 0)
            }

            HStack {
                Toggle("纯菜单栏模式", isOn: $container.menuBarOnlyMode)
                    .font(.caption)
                    .toggleStyle(.checkbox)

                Toggle("详细诊断日志", isOn: Binding(get: { logging }, set: changeLogging))
                    .font(.caption)
                    .toggleStyle(.checkbox)
                    .help("投屏时每秒记录本机和电视的性能数据，仅保存在本机")
                Button(action: openLogs) {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("打开诊断日志目录")
                .accessibilityLabel("打开诊断日志目录")
                Spacer()

                Text("v\(appVersionText)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(20)
    }

    @ViewBuilder
    private var statusHeaderBanner: some View {
        switch castController.state {
        case .idle:
            HStack {
                Image(systemName: container.isSelectedDeviceOffline ? "wifi.slash" : "airplayvideo")
                    .font(.title2)
                    .foregroundStyle(idleHeaderTint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(idleHeaderTitle)
                        .font(.headline)
                    Text(idleHeaderSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        case .connecting(let device):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在连接 \(device.roomName)…")
                    .font(.headline)
                Spacer()
                Button("取消") {
                    Task { await container.disconnect() }
                }
                .controlSize(.small)
            }
        case .pinRequired(let device, _):
            HStack(spacing: 10) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(.orange)
                Text("等待输入 \(device.roomName) 的 4 位投屏 PIN 码")
                    .font(.headline)
                Spacer()
            }
        case .streaming(let session):
            HStack {
                Circle()
                    .fill(Color.green)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在投屏 · \(session.device.roomName)")
                        .font(.headline)
                    Text("\(session.mode.displayTitle)\(session.windowAppName.map { " · \($0)" } ?? "") · \(String(session.width))×\(String(session.height)) · 编码 \(String(Int(castController.telemetry.fps))) fps · RTT \(castController.telemetry.formattedRttText) · \(castController.telemetry.transport.uppercased())")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(10)
            .background(Color.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        case .reconnectingGrace(let session, let remaining):
            HStack {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.mode == .appWindow
                         ? "网络波动，应用窗口保活重连中… (\(remaining)s)"
                         : "网络波动，虚拟副屏保活重连中… (\(remaining)s)")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text(session.mode == .appWindow
                         ? "保留 \(session.windowAppName ?? "所选应用") 窗口投屏会话，恢复后自动续传"
                         : "保持 \(session.device.roomName) 副屏窗口不弹回主屏")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        case .preempted(let by):
            HStack {
                Image(systemName: "person.2.wave.2")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("投屏已结束：电视当前已由 \(by) 接管")
                        .font(.subheadline.weight(.medium))
                    Text("虚拟副屏已平稳回收，本机声音已恢复。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("知道了") { castController.clearPreemptedNotice() }
                    .controlSize(.small)
            }
            .padding(10)
            .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var idleHeaderTint: Color {
        if container.isSelectedDeviceOffline { return .orange }
        if let target = resolvedTargetDevice, target.isBusy {
            return target.preemptionPolicy == .firstLocked ? .red : .orange
        }
        return .blue
    }

    private var idleHeaderTitle: String {
        if container.isSelectedDeviceOffline {
            return "所选目标电视已离线"
        }
        return resolvedTargetDevice?.roomName ?? "未选择目标电视"
    }

    private var idleHeaderSubtitle: String {
        if container.isSelectedDeviceOffline {
            return "原目标电视已不可达，请在左侧重新选择目标电视或使用快连码"
        }
        guard let target = resolvedTargetDevice else {
            return "请从左侧选择电视或输入快连码"
        }
        let statusText: String
        if target.isBusy {
            statusText = target.preemptionPolicy == .firstLocked
                ? "电视已锁定占用，暂不可投"
                : "占用中 · 支持后投接管"
        } else if target.requiresPin {
            statusText = "空闲就绪 · 需输入 PIN 码"
        } else {
            statusText = "空闲就绪"
        }
        return "\(target.screenSpec.compactLabel) · \(target.host):\(String(target.port)) · \(statusText)"
    }

    private var isTargetLockedBusy: Bool {
        guard let target = resolvedTargetDevice else { return false }
        return target.isBusy && target.preemptionPolicy == .firstLocked
    }

    private var primaryButtonTitle: String {
        if container.isSelectedDeviceOffline {
            return "目标已离线，请重选"
        }
        guard let target = resolvedTargetDevice else {
            return "输入快连码连接"
        }
        if target.isBusy {
            return target.preemptionPolicy == .firstLocked
                ? "电视已锁定占用，暂不可投"
                : "接管 \(target.roomName)…"
        }
        switch castController.selectedMode {
        case .mirror:
            return "镜像到 \(target.roomName)"
        case .extend:
            return "扩展副屏到 \(target.roomName)"
        case .appWindow:
            return "共享窗口到 \(target.roomName)"
        }
    }

    @ViewBuilder
    private var primaryActionButton: some View {
        if castController.isCasting {
            Button(role: .destructive) {
                Task { await container.disconnect() }
            } label: {
                Label("断开连接", systemImage: "stop.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.vertical, 5)
                    .padding(.horizontal, 16)
                    .frame(minWidth: 270, maxWidth: 330)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
        } else {
            Button {
                container.uiAlertMessage = nil
                if let target = resolvedTargetDevice {
                    if castController.selectedMode == .appWindow && castController.selectedWindow == nil {
                        container.openWindowPicker(autoStartCast: true, targetDeviceID: target.id)
                    } else {
                        Task { await container.connect(to: target) }
                    }
                } else if !container.isSelectedDeviceOffline {
                    container.showQuickConnectSheet = true
                }
            } label: {
                Label(primaryButtonTitle, systemImage: isTargetLockedBusy ? "lock.fill" : "play.display")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.vertical, 5)
                    .padding(.horizontal, 16)
                    .frame(minWidth: 270, maxWidth: 330)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(isConnecting || isTargetLockedBusy || container.isSelectedDeviceOffline)
        }
    }

    @ViewBuilder
    private var appWindowSummarySection: some View {
        HStack(spacing: 10) {
            if let win = castController.selectedWindow {
                if let icon = ShareableWindowEnumerator.appIcon(forPID: win.owningPID) {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 28, height: 28)
                } else {
                    Image(systemName: "macwindow")
                        .font(.title3)
                        .foregroundStyle(.blue)
                        .frame(width: 28, height: 28)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(win.appName.isEmpty ? "应用窗口" : win.appName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text("\(String(win.width))×\(String(win.height))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(win.displayTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                Image(systemName: "macwindow.badge.plus")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("尚未选择应用窗口")
                        .font(.subheadline.weight(.medium))
                    Text("画面仅此窗口，声音来自所选整个应用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Button(castController.selectedWindow == nil ? "选择应用窗口…" : "更换窗口…") {
                container.openWindowPicker(
                    autoStartCast: false,
                    targetDeviceID: resolvedTargetDevice?.id ?? container.selectedDeviceID,
                    switchActiveSession: castController.isCasting
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Always reflects the ACTUAL active sharing scope while streaming, and the prepared scope when idle.
    private var effectiveModeForPrivacyCopy: CastMode {
        switch castController.state {
        case .streaming(let session), .reconnectingGrace(let session, _):
            return session.mode
        default:
            return castController.selectedMode
        }
    }

    private var effectiveAppNameForPrivacyCopy: String? {
        switch castController.state {
        case .streaming(let session), .reconnectingGrace(let session, _):
            return session.windowAppName
        default:
            return castController.selectedWindow?.appName
        }
    }

    private var audioRoutingForegroundStyle: Color {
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

    private var audioRoutingDescription: String {
        if castController.isCasting {
            switch castController.audioShareStatus {
            case .off:
                return "仅共享画面，声音留在 Mac 本机输出。"
            case .systemAudioActive(let localMuted):
                return localMuted
                    ? "正在转发系统声音至电视（本机扬声器已静音，断开后自动恢复）。"
                    : "正在转发系统声音至电视（电脑与电视同时发声）。"
            case .appAudioActive(let appName, let localMuted):
                return localMuted
                    ? "画面仅此窗口，正在转发「\(appName)」整应用声音（已静音该应用本机输出），其他应用与通知保持私密。"
                    : "画面仅此窗口，正在转发「\(appName)」整应用声音（电脑与电视同时发声），其他应用与通知不会外泄。"
            case .waitingForAppAudio(let appName):
                return "画面投屏正常，正在等待「\(appName)」发声后自动接入应用音频（不采集桌面其他声音）。"
            case .videoOnlySilent(let reason):
                return "仅共享画面（音频捕获未启用，无音频发送：\(reason)）。"
            }
        }

        if !castController.audioToTVEnabled {
            return "仅共享画面，声音留在 Mac 本机输出。"
        }
        if effectiveModeForPrivacyCopy == .appWindow {
            if let appName = effectiveAppNameForPrivacyCopy, !appName.isEmpty {
                return castController.dualAudioEnabled
                    ? "画面仅此窗口，声音来自所选整个应用「\(appName)」（电脑与电视同时发声），其他应用与通知不会外泄。"
                    : "画面仅此窗口，声音来自所选整个应用「\(appName)」（静音该应用本机输出），其他应用与通知保持私密。"
            }
            return "画面仅此窗口，声音来自所选整个应用，微信、Slack 与系统通知不会泄漏。"
        }
        return castController.dualAudioEnabled
            ? "本机扬声器与电视将同时输出声音。"
            : "本机扬声器将自动静音，断开后自动恢复。"
    }

    private var isConnecting: Bool {
        if case .connecting = castController.state { return true }
        return false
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

    private var modeBinding: Binding<CastMode> {
        Binding(
            get: { castController.selectedMode },
            set: { newMode in
                if newMode == .appWindow && castController.selectedWindow == nil {
                    if castController.isCasting {
                        // Do NOT mutate active selectedMode before user confirms a window!
                        container.openWindowPicker(
                            autoStartCast: false,
                            targetDeviceID: activeDeviceID ?? container.selectedDeviceID,
                            switchActiveSession: true
                        )
                    } else {
                        castController.selectedMode = .appWindow
                        Task {
                            await castController.switchMode(to: .appWindow)
                            await castController.refreshShareableWindows()
                        }
                    }
                } else {
                    Task { await castController.switchMode(to: newMode) }
                }
            }
        )
    }

    private var presetBinding: Binding<VirtualDisplayPreset> {
        Binding(
            get: { castController.selectedPreset.clamped(to: effectiveCapabilityDevice) },
            set: { preset in
                let clamped = preset.clamped(to: effectiveCapabilityDevice)
                Task { await castController.updateExtendPreset(to: clamped) }
            }
        )
    }

    private var mirrorDisplayBinding: Binding<UInt32?> {
        Binding(
            get: { castController.selectedMirrorDisplayID },
            set: { newID in
                if let newID {
                    Task { await castController.selectMirrorDisplay(newID) }
                }
            }
        )
    }

    private var mirrorAspectBinding: Binding<MirrorAspectMode> {
        Binding(
            get: { castController.mirrorAspectMode },
            set: { ratio in Task { await castController.updateMirrorAspectMode(to: ratio) } }
        )
    }

    private var mirrorResolutionBinding: Binding<MirrorResolutionPreset> {
        Binding(
            get: { castController.mirrorResolutionPreset.clamped(to: effectiveCapabilityDevice) },
            set: { preset in
                let clamped = preset.clamped(to: effectiveCapabilityDevice)
                Task { await castController.updateMirrorResolutionPreset(to: clamped) }
            }
        )
    }

    private var windowResolutionBinding: Binding<MirrorResolutionPreset> {
        Binding(
            get: { castController.windowResolutionPreset.clamped(to: effectiveCapabilityDevice) },
            set: { preset in
                let clamped = preset.clamped(to: effectiveCapabilityDevice)
                Task { await castController.updateWindowResolutionPreset(to: clamped) }
            }
        )
    }

    private var qualityTierBinding: Binding<StreamQualityTier> {
        Binding(
            get: { castController.qualityTier },
            set: { tier in castController.updateQualityTier(to: tier) }
        )
    }

    private var audioToTvBinding: Binding<Bool> {
        Binding(
            get: { castController.audioToTVEnabled },
            set: { enabled in Task { await castController.setAudioToTV(enabled) } }
        )
    }

    private var dualAudioBinding: Binding<Bool> {
        Binding(
            get: { castController.dualAudioEnabled },
            set: { enabled in Task { await castController.setDualAudio(enabled) } }
        )
    }
}

struct RemoteDisplayPicker: View {
    let controller: CastController

    var body: some View {
        if let state = controller.remoteDisplay {
            if state.current == nil {
                Label("目标显示器已断开，等待恢复", systemImage: "display.trianglebadge.exclamationmark")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !state.choices.isEmpty {
                Picker("目标显示器", selection: Binding(
                    get: { state.current?.id ?? "" },
                    set: { id in Task { await controller.selectRemoteDisplay(id) } }
                )) {
                    if state.current == nil { Text("显示器已断开").tag("") }
                    ForEach(Array(state.choices.enumerated()), id: \.element.id) { index, screen in
                        Text(verbatim: "显示器 \(index + 1) · \(screen.width)×\(screen.height)").tag(screen.id)
                    }
                }
            }
        }
    }
}

struct DesktopFitControls: View {
    let controller: CastController
    let device: DiscoveredDevice
    let target: DisplayTarget
    let compact: Bool

    var activeFit: DesktopFit? { controller.activeDesktopFit ?? controller.desktopFit(for: device) }

    private var cap: DeviceResolutionSpec {
        if case .streaming(let session) = controller.state { return device.resolutionSpec(for: session.codec) }
        return device.resolutionSpec
    }

    struct Resolution: Identifiable {
        let shortEdge: Int
        let scale: Int
        let title: String

        enum ID: Hashable { case maximum(Int), reduced(Int) }
        var id: ID { shortEdge == 0 ? .maximum(scale) : .reduced(shortEdge) }
    }

    var selection: Resolution.ID {
        let edge = controller.desktopShortEdge
        return edge == 0 ? .maximum(controller.desktopScale) : .reduced(edge)
    }

    var resolutions: [Resolution] {
        guard let maximum = target.fit(cap: cap) else { return [] }
        let pixels = "\(maximum.width)×\(maximum.height)"
        let spec = DeviceResolutionSpec(width: maximum.width, height: maximum.height)
        let prefix = spec.supports4K ? spec.tierBadge + " " : ""
        var result = [Resolution(shortEdge: 0, scale: 0, title: "自动匹配 · \(pixels)")]
        for scale in [200, 150] {
            guard let mode = target.fit(cap: cap, scalePercent: scale) else { continue }
            let label = "\(prefix)HiDPI · \(mode.logicalWidth)×\(mode.logicalHeight) 视野"
            result.append(Resolution(shortEdge: 0, scale: scale, title: label))
        }
        result.append(Resolution(shortEdge: 0, scale: 100, title: "\(prefix)原生 1:1 · \(pixels)"))
        var reduced: [DeviceResolutionSpec: Int] = [:]
        for edge in [2160, 1440, 1080] {
            if let mode = target.fit(cap: cap, shortEdge: edge) {
                guard mode.width < maximum.width || mode.height < maximum.height || controller.desktopShortEdge == edge else { continue }
                let key = DeviceResolutionSpec(width: mode.width, height: mode.height)
                let label = "\(mode.width)×\(mode.height) · \(edge == 1080 ? "低延迟" : edge == 2160 ? "4K 上限" : "均衡")"
                let option = Resolution(shortEdge: edge, scale: controller.desktopScale, title: label)
                if let index = reduced[key] {
                    if controller.desktopShortEdge == edge { result[index] = option }
                } else {
                    reduced[key] = result.count
                    result.append(option)
                }
            }
        }
        return result
    }

    func select(_ option: Resolution) async {
        await controller.updateDesktop(shortEdge: option.shortEdge, scale: option.scale)
    }

    var body: some View {
        let options = resolutions
        VStack(alignment: .leading, spacing: compact ? 4 : 7) {
            Picker("副屏分辨率", selection: Binding(
                get: { selection },
                set: { id in
                    if let option = options.first(where: { $0.id == id }) {
                        Task { await select(option) }
                    }
                }
            )) {
                ForEach(options) { option in
                    Text(verbatim: option.title).tag(option.id)
                }
            }
            Picker("HiDPI 缩放", selection: Binding(
                get: { controller.desktopScale },
                set: { scale in Task { await controller.updateDesktop(scale: scale) } }
            )) {
                Text("自动").tag(0)
                Text("原生").tag(100)
                Text("150%").tag(150)
                Text("200%").tag(200)
            }.pickerStyle(.segmented)
            if let active = activeFit {
                let mode = active.preset
                let preview = controller.remoteDisplay == nil && controller.desktopScale == 0
                let kind = mode.isHiDPI ? "HiDPI" : "原生 1:1"
                let desktop = "\(active.logicalWidth)×\(active.logicalHeight)"
                let output = "\(active.width)×\(active.height) @ \(active.hz) Hz"
                let info = preview ? "连接后自动匹配桌面视野 · 预计输出 \(output)"
                                   : "\(kind) · 桌面 \(desktop) · 输出 \(output)"
                Text(verbatim: info)
                    .font(compact ? .caption2 : .caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if controller.desktopShortEdge == 0 && (active.width < target.width - 1 || active.height < target.height - 1) {
                    Text("受当前设备或编解码能力限制，已按目标屏比例降低输出分辨率。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !compact {
                    let backing = "\(mode.backingPixelWidth)×\(mode.backingPixelHeight)"
                    let render = preview ? "" : " · \(mode.isHiDPI ? "Retina 2× " : "")渲染 \(backing)"
                    Text(verbatim: "目标屏 \(target.width)×\(target.height)\(render)")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .controlSize(compact ? .small : .regular)
    }
}

struct DirectAudioQualityPicker: View {
    @Binding var selection: DirectAudioQuality

    init(selection: Binding<DirectAudioQuality>) {
        _selection = selection
    }

    init(controller: CastController) {
        self.init(selection: Binding(
            get: { controller.audioQuality },
            set: { quality in Task { await controller.updateAudioQuality(to: quality) } }
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Picker("音质（双声道）", selection: $selection) {
                ForEach(DirectAudioQuality.allCases, id: \.self) { tier in
                    Text(tier.displayTitle + (tier == .khz24 ? "（默认）" : "")).tag(tier)
                }
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            if selection == .khz32 {
                Text("32 kHz 等效采用 48 kHz 编码，音频带宽限制为 16 kHz。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct DeviceCardRow: View {
    let device: DiscoveredDevice
    let isSelected: Bool
    let isFavorite: Bool
    let isActiveTarget: Bool
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isActiveTarget ? "tv.inset.filled" : "tv")
                .font(.title3)
                .foregroundStyle(isActiveTarget ? .green : .blue)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(device.roomName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .help(device.roomName)
                    if device.requiresPin {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                HStack(spacing: 6) {
                    Text(device.screenSpec.compactLabel)
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(device.screenSpec.supports4K ? .green : .secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            device.screenSpec.supports4K ? Color.green.opacity(0.15) : Color.secondary.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .fixedSize()
                    if let code = device.quickConnectCode {
                        Text(code)
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                            .fixedSize()
                    }
                }
                if !device.organizationName.isEmpty {
                    Text(device.organizationName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 4) {
                Button(action: onToggleFavorite) {
                    Image(systemName: isFavorite ? "star.fill" : "star")
                        .foregroundStyle(isFavorite ? .yellow : .secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
                .help(isFavorite ? "取消收藏" : "收藏此电视")

                HStack(spacing: 4) {
                    Circle()
                        .fill(device.isBusy ? (device.preemptionPolicy == .firstLocked ? Color.red : Color.orange) : Color.green)
                        .frame(width: 6, height: 6)
                    Text(statusLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize()
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(borderColor, lineWidth: borderLineWidth)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .accessibilityAddTraits(.isButton)
    }

    private var isUsable: Bool {
        !(device.isBusy && device.preemptionPolicy == .firstLocked)
    }

    private var borderColor: Color {
        if isSelected {
            return .accentColor
        }
        return isUsable ? Color.blue.opacity(0.55) : Color.red.opacity(0.35)
    }

    private var borderLineWidth: CGFloat {
        if isSelected {
            return 1.5
        }
        return isUsable ? 1.2 : 1
    }

    private var statusLabel: String {
        if device.isBusy {
            return device.preemptionPolicy == .firstLocked ? "已锁定" : "占用"
        }
        return device.estimatedLatencyMs.map { "\($0)ms" } ?? "在线"
    }
}

private struct OfflineFavoriteRow: View {
    let record: FavoriteDeviceRecord
    let onRetry: () -> Void
    let onUnfavorite: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "tv.slash")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 3) {
                Text(record.roomName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(record.roomName)
                Text("\(record.resolutionSpec.compactLabel) · \(record.host):\(String(record.port)) · 上次可用，点击重试")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onUnfavorite) {
                Image(systemName: "star.fill")
                    .foregroundStyle(.yellow.opacity(0.7))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
            .help("取消收藏")
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.secondary.opacity(0.12), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onRetry)
        .accessibilityAddTraits(.isButton)
    }
}

private struct QuickConnectSheet: View {
    @Bindable var container: AppContainer
    @State private var inputText: String = ""
    @Environment(\.dismiss) private var dismiss

    private var previewEndpoint: ResolvedEndpoint? {
        try? QuickConnectResolver.resolve(inputText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("快连码或 IP 直连")
                .font(.headline)
            Text("输入电视待机屏显示的 6 位快连码（如 000-5CC）或局域网 IP / IP:Port，适用于跨 VLAN 屏蔽组播环境。")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("000-5CC 或 192.168.1.88:9870", text: $inputText)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))

            if let ep = previewEndpoint {
                Label("解析目标：\(ep.host):\(String(ep.port))", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else if !inputText.trimmingCharacters(in: .whitespaces).isEmpty {
                Label("请输入有效的 6 位快连码或 IPv4 地址", systemImage: "xmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("仅检测") {
                    let target = inputText
                    dismiss()
                    Task { await container.connectUsingQuickCodeOrAddress(target, inspectOnly: true) }
                }
                .disabled(previewEndpoint == nil || container.castController.activeTargetDevice != nil)
                Button("立即连接") {
                    let target = inputText
                    dismiss()
                    Task { await container.connectUsingQuickCodeOrAddress(target) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(previewEndpoint == nil)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

private struct PinChallengeSheet: View {
    let castController: CastController
    @Binding var pinDigits: String
    @FocusState private var isPinFieldFocused: Bool

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.rectangle.on.rectangle")
                .font(.largeTitle)
                .foregroundStyle(.blue)
            Text("请输入电视屏幕上的 4 位投屏 PIN 码")
                .font(.headline)

            TextField("4 位数字", text: $pinDigits)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 26, weight: .bold, design: .monospaced))
                .multilineTextAlignment(.center)
                .frame(width: 160)
                .focused($isPinFieldFocused)
                .disabled(castController.isSubmittingPin)
                .onChange(of: pinDigits) { _, newValue in
                    guard !castController.isSubmittingPin else { return }
                    let filtered = String(newValue.filter(\.isNumber).prefix(4))
                    if filtered != newValue {
                        pinDigits = filtered
                    }
                    if filtered.count == 4 {
                        Task {
                            await castController.submitPin(filtered)
                            if case .pinRequired = castController.state, castController.lastError != nil {
                                pinDigits = ""
                                isPinFieldFocused = true
                            }
                        }
                    }
                }

            if castController.isSubmittingPin {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在校验 PIN 码…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let err = castController.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            Button("取消") {
                pinDigits = ""
                Task { await castController.cancelPinEntry() }
            }
            .disabled(castController.isSubmittingPin)
        }
        .padding(24)
        .frame(width: 320)
        .onAppear {
            pinDigits = ""
            isPinFieldFocused = true
        }
    }
}

private struct CertVerificationSheet: View {
    let pending: PendingCertVerification
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.title)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("电视 TLS 证书指纹已变更")
                        .font(.headline)
                    Text("\(pending.device.roomName)（\(pending.device.host):\(String(pending.device.port))）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text("该电视呈现的 TLS 证书与上次信任的指纹不一致。如果电视重装了应用或更换了设备，请先在电视端「遥控器菜单 → 设备指纹」核对以下 SHA-256 指纹一致后再继续。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("上次信任指纹（Expected）")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(TrustedDeviceCertStore.formatFingerprint(pending.expectedFingerprint))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("当前电视指纹（Actual）")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(TrustedDeviceCertStore.formatFingerprint(pending.actualFingerprint))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                }
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel) {
                    onCancel()
                }
                Button("已核对电视指纹，重新信任并连接") {
                    onConfirm()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
