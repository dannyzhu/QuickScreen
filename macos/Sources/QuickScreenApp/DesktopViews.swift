import CoreImage.CIFilterBuiltins
import QuickScreenKit
import QuickScreenSystem
import SwiftUI

struct ReceiverDisplayModePicker: View {
    @Binding var selection: MacReceiver.DisplayMode

    var body: some View {
        Picker("窗口显示方式", selection: $selection) {
            Text("窗口").tag(MacReceiver.DisplayMode.window)
            Text("全屏").tag(MacReceiver.DisplayMode.fullscreen)
            Text("画中画").tag(MacReceiver.DisplayMode.pip)
        }
    }
}

struct DesktopReceiverView: View {
    @Bindable var receiver: DesktopReceiver
    private var session: MacReceivingSession { receiver.session }
    private var config: MacReceiver.Settings { session.service.settings }
    @State private var showingCode = false
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                adaptiveRow {
                    HStack(spacing: 14) {
                        Image(systemName: "display.and.arrow.down")
                            .font(.system(size: 28)).foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(config.broadcastName).font(.title2.bold()).lineLimit(1)
                            Text(receiver.status)
                                .foregroundStyle(session.service.configurationInvalid || receiver.errorMessage != nil
                                                 ? Color.orange : Color.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Toggle("允许接收投屏", isOn: $receiver.requested)
                        .toggleStyle(.switch)
                }
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        if let d = session.service.endpoint {
                            let address = DesktopReceiver.address(d)
                            adaptiveRow {
                                if let code = d.quickConnectCode {
                                    Text(code).font(.title.monospaced().bold()).foregroundStyle(Color.accentColor)
                                }
                                HStack(spacing: 12) {
                                    Text(verbatim: address).monospacedDigit()
                                    Button(copied ? "已复制" : "复制地址") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(address, forType: .string)
                                        copied = true
                                    }
                                }
                                Spacer(minLength: 0)
                                if let pin = session.service.temporaryPin, session.source.isEmpty {
                                    Text("PIN  " + pin).font(.headline.monospaced())
                                }
                            }.textSelection(.enabled)
                            Divider()
                        }
                        adaptiveRow {
                            health("Direct", true, session.enabled)
                            Spacer(minLength: 0)
                            health("AirPlay", config.airPlay, session.airReady)
                            Spacer(minLength: 0)
                            health("DLNA", config.dlna, session.dlnaReady)
                        }
                        if session.service.requiresPin {
                            Text("启用 PIN 时仅允许 Direct 投屏。").font(.callout).foregroundStyle(.secondary)
                        } else if config.airPlay && !session.airReady && !session.air.isAvailable {
                            Text(session.air.usesBundledHelper
                                ? "AirPlay 组件缺失或校验失败，请从原始 DMG 重新安装完整的 QuickScreen。"
                                : "缺少可用的 AirPlay 组件，请安装包含 AirPlay 的 QuickScreen 版本。")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }.padding(12)
                }
                if !session.source.isEmpty { controls }
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        displaySettings
                        if session.display.screenUnavailable {
                            Text("目标显示器已断开，画面已隐藏。请接回显示器或选择其他屏幕。").foregroundStyle(.orange)
                        }
                        Divider()
                        adaptiveRow {
                            Menu("待机素材") {
                                if session.service.wallpaperURLs.isEmpty {
                                    Button("选择图片或轮播文件夹…") { receiver.chooseAsset() }
                                } else {
                                    Button("在 Web 设置管理轮播图片…") { receiver.settings() }
                                }
                                if session.service.logoURL == nil {
                                    Button("选择标志…") { receiver.chooseAsset(logo: true) }
                                } else {
                                    Button("在 Web 设置管理标志…") { receiver.settings() }
                                }
                                if session.nativeLogo != nil {
                                    Button("移除标志") { receiver.clearAsset(logo: true) }
                                }
                            }.fixedSize()
                            if session.wallpaper != nil && session.service.wallpaperURLs.isEmpty { Button("恢复默认背景") { receiver.clearAsset() } }
                            Spacer()
                            if let window = session.display.window {
                                Button("前往接收画面") { window.makeKeyAndOrderFront(nil) }
                            }
                        }
                    }.padding(12)
                }
                HStack {
                    Button("在浏览器中打开设置") { receiver.settings() }.buttonStyle(.borderedProminent)
                    Button("刷新状态") { receiver.refresh() }.disabled(!session.enabled)
                }
                Text("每次启动时，接收服务默认关闭。请仅在可信网络开启接收。锁屏或休眠将断开会话，解锁后恢复等待。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: 620).padding(.horizontal, 18).padding(.vertical, 22).frame(maxWidth: .infinity)
        }
        .onChange(of: session.service.endpoint.map { DesktopReceiver.address($0) }) { _, _ in copied = false }
    }

    private func adaptiveRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12, content: content)
            VStack(alignment: .leading, spacing: 10, content: content)
        }
    }

    private var displaySettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            adaptiveRow {
                Toggle("显示待机画面", isOn: $receiver.showStandby)
                    .toggleStyle(.switch)
                    .disabled(session.service.configurationInvalid)
                Spacer(minLength: 0)
                Picker("显示器", selection: $receiver.outputScreen) {
                    Text("自动跟随接收窗口").tag("auto")
                    Text("系统主显示器").tag("primary")
                    Divider()
                    ForEach(session.monitors) { screen in
                        Text("\(screen.name) · \(screen.target.width)×\(screen.target.height)").tag(screen.id)
                    }
                    if !["auto", "primary"].contains(config.outputScreen),
                       !session.monitors.contains(where: { $0.id == config.outputScreen }) {
                        Text("指定显示器已断开").tag(config.outputScreen)
                    }
                }
                .frame(maxWidth: 310)
                .disabled(session.service.configurationInvalid)
            }
            Text(config.showStandby
                 ? "投屏结束后回到待机画面。已进入全屏时，开始和结束投屏都会保持全屏。"
                 : "空闲时隐藏接收窗口，收到投屏后按下方选择的方式显示。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            adaptiveRow {
                Text("显示方式")
                ReceiverDisplayModePicker(selection: $receiver.preferredDisplayMode)
                    .labelsHidden().pickerStyle(.segmented)
            }.disabled(session.service.configurationInvalid)
            adaptiveRow {
                Toggle("始终置顶", isOn: $receiver.alwaysOnTop)
                Toggle("显示调试信息", isOn: $receiver.debug)
                Toggle("允许发送端选择目标显示器", isOn: $receiver.allowDisplaySelection)
                    .help("仅对已连接的 QuickScreen 发送端开放，选择只在本次投屏中生效。")
            }
            .toggleStyle(.checkbox)
            .disabled(session.service.configurationInvalid)
        }
    }

    private func health(_ name: String, _ allowed: Bool, _ running: Bool) -> some View {
        let direct = name == "Direct"
        let restricted = !direct && (session.service.requiresPin || session.service.connected && config.policy == .firstLocked)
        let paused = restricted || session.service.sending || name == "AirPlay" && session.source == "DLNA" && config.policy == .firstLocked
        let state = !allowed ? "已禁用" : !session.enabled ? "未开启" : paused ? "已暂停" : running ? "可用" : "不可用"
        return HStack(spacing: 6) {
            Circle().fill(state == "可用" ? Color.green : state == "不可用" ? .orange : .secondary).frame(width: 8, height: 8)
            Text(name).bold()
            Text(state).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var controls: some View {
        GroupBox {
            VStack(spacing: 12) {
                HStack {
                    Text(session.source).bold()
                    if session.source == "Direct" {
                        Text(verbatim: "\(session.service.width) × \(session.service.height) · \(session.service.codec.rawValue.uppercased())")
                    }
                    Spacer()
                    Button(session.remote.isActive ? "撤销遥控" : "手机遥控") {
                        if session.remote.isActive { session.remote.revoke() }
                        else { receiver.grantRemote(); showingCode = session.remote.url != nil }
                    }
                    .popover(isPresented: $showingCode) {
                        VStack {
                            if let url = session.remote.url, let code = Self.qrCode(url) {
                                Image(nsImage: code).interpolation(.none).resizable().frame(width: 196, height: 196).padding(12).background(.white)
                                Text("可信局域网内扫码 · 90 秒内有效")
                                Text("仅控制本次播放，最长 30 分钟。").foregroundStyle(.secondary)
                            } else { Text(session.remote.isActive ? "已授权遥控" : "二维码已失效") }
                        }.padding()
                    }
                    Button("结束接收", role: .destructive) { session.endSession() }
                }
                ReceiverMediaControls(session: session)
            }.padding(12)
        }
    }

    private static func qrCode(_ url: URL) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let image = filter.outputImage?.transformed(by: .init(scaleX: 6, y: 6)),
              let cg = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: cg, size: .zero)
    }
}

struct ReceiverMediaControls: View {
    let session: MacReceivingSession
    private var player: ReceiverPlayer { session.player }
    var body: some View {
        let state = session.controls
        VStack {
            HStack {
                if state.isActive {
                    Button(state.isPlaying ? "暂停" : "继续") { player.isPlaying ? player.pause() : player.resume() }
                    if state.duration > 0 {
                        Slider(value: Binding(get: { state.position }, set: { player.seek($0) }), in: 0...state.duration)
                            .accessibilityLabel("播放进度")
                        Text("\(Int(state.position)) / \(Int(state.duration)) 秒").monospacedDigit()
                    }
                }
                Spacer()
                Toggle("静音", isOn: Binding(get: { state.muted },
                                           set: { player.muted = $0; session.playback.muted = $0 }))
                Slider(value: Binding(get: { state.volume },
                                      set: { player.volume = $0; session.playback.volume = $0 }), in: 0...1)
                    .frame(width: 90).accessibilityLabel("音量")
            }
            if state.isActive {
                Text("在播放画面上点按右键或按 ⌘K，可调整播放速度、视频轨道和字幕。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct SenderSummary: View {
    let container: AppContainer
    let device: DiscoveredDevice
    private var tools: SenderTools { container.sender }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if tools.running { ProgressView().controlSize(.small) }
                Text(summary).font(.caption).lineLimit(2)
                    .foregroundStyle(tools.conflict ? Color.orange : .secondary)
                Spacer()
                Button("检测与偏好") {
                    if container.castController.activeTargetDevice == nil {
                        container.selectedDeviceID = device.id
                    }
                    tools.showDetails = true
                }
                .controlSize(.small)
            }
        }
    }

    private var summary: String {
        if tools.conflict { return "已保存的分辨率超出设备能力，请确认本次设置" }
        if tools.running { return tools.full ? "完整检测中…" : "快速检测中…" }
        if let report = tools.report { return report.summary }
        if tools.saved?.enabled == true { return "已采用设备专属偏好" }
        return tools.message ?? "选择目标可快速检测连接质量"
    }
}

private extension CastPreferences {
    func describe(_ field: Field) -> String {
        switch field {
        case .mode: return mode.displayTitle
        case .extended: return extended.displayTitle
        case .mirror: return mirror.displayTitle
        case .window: return window.displayTitle
        case .quality: return quality.displayTitle
        case .aspect: return aspect.displayTitle
        case .audio: return !audio ? "仅本机" : (dualAudio ? "同时输出" : "接收端") + " · " + audioQuality.displayTitle
        case .fixedFPS: return fixedFPS == 0 ? "自动" : "\(fixedFPS) fps"
        case .automatic: return automatic ? "允许" : "关闭"
        }
    }
}

private extension CastPreferences.Field {
    var title: String {
        switch self {
        case .mode: return "投屏模式"
        case .extended: return "扩展副屏"
        case .mirror: return "镜像清晰度"
        case .window: return "窗口清晰度"
        case .quality: return "画质"
        case .aspect: return "画面比例"
        case .audio: return "声音"
        case .fixedFPS: return "软编帧率"
        case .automatic: return "自动降分辨率"
        }
    }
}

struct SenderDetails: View {
    @Bindable var tools: SenderTools
    let controller: CastController
    @State private var pin = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(tools.diagnosticEndpoint?.roomName ?? tools.target?.roomName ?? "目标详情", systemImage: "desktopcomputer")
                    .font(.title3.weight(.semibold)).lineLimit(1)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    quality
                    Divider()
                    if tools.diagnosticEndpoint == nil {
                        preferences
                    } else {
                        Text("此端点仅支持网络诊断，暂不提供普通投屏。").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
            }
            if tools.diagnosticEndpoint == nil, let notice = tools.notice { Text(notice).foregroundStyle(.secondary) }
        }
        .padding(20)
        .frame(width: 630, height: 580)
        .onDisappear {
            pin = ""
            tools.finishInspection()
            if tools.running && tools.full { tools.cancel() }
        }
    }

    @ViewBuilder private var quality: some View {
        HStack {
            Text("连接质量").font(.headline)
            Spacer()
            if tools.running {
                ProgressView().controlSize(.small)
                Button("取消检测") { tools.cancel() }
            } else if controller.activeTargetDevice == nil {
                Button("重新快速检测") { pin = ""; tools.run() }
            }
        }
        if controller.activeTargetDevice != nil {
            Text("投屏期间暂停检测及设置写入。").foregroundStyle(.secondary)
        } else if tools.running {
            Text(tools.full ? "正在检测连接、传输、编码与接收，完成后给出建议。" : "快速检测中…")
        } else if let report = tools.report {
            Text(report.summary).fontWeight(.semibold)
            Text(report.detail).font(.callout).textSelection(.enabled)
            if (tools.diagnosticEndpoint ?? tools.target)?.isBusy == true {
                Text("对方正在使用，空闲后可测。").foregroundStyle(.secondary)
            } else if report.reachable && report.canTest {
                HStack {
                    if report.requiresPin && !report.localOnly {
                        SecureField("接收端 PIN", text: $pin).frame(width: 110)
                    }
                    Button(report.localOnly ? "检测本机编码" : "完整检测") {
                        tools.run(full: true, pin: pin)
                        pin = ""
                    }
                    .disabled(!report.localOnly && report.requiresPin && (pin.count != 4 || !pin.allSatisfy(\.isNumber)))
                    Text(report.localOnly
                         ? "仅本机合成图，不验证接收解码。"
                         : "静音合成画面，最多 20 秒、64 MiB、50 Mbps。")
                        .foregroundStyle(.secondary)
                }
            }
            if let suggestion = tools.suggested, suggestion != tools.current {
                GroupBox("检测建议") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(CastPreferences.Field.allCases, id: \.self) { field in
                            if tools.current.describe(field) != suggestion.describe(field) {
                                Text("\(field.title)　\(tools.current.describe(field)) → \(suggestion.describe(field))")
                            }
                        }
                        HStack {
                            Button("仅本次使用") { tools.useRecommendation(save: false) }
                            Button("保存到此设备") { tools.useRecommendation(save: true) }.disabled(!tools.canSave)
                            Button("保留原设置") { tools.cancel() }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }
            }
        } else {
            Text(tools.message ?? "尚未检测。").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var preferences: some View {
        Text("记住此设备的投屏设置").font(.headline)
        if case let .streaming(session) = controller.state {
            Text("实际协商　\(session.width) × \(session.height) · \(session.fps) fps · \(session.codec.rawValue.uppercased())")
        }
        if tools.conflict {
            Text("设备暂不支持已选分辨率。确认后仅本次使用可用档位，保存值保持不变。")
                .foregroundStyle(.orange)
            Button("确认本次使用可用档位") { tools.acceptAvailable() }
        }
        if !tools.canSave && controller.activeTargetDevice == nil {
            Text("需确认设备 ID 和证书后才能记住。请重新检测，旧版接收端请先完成一次正常连接。")
                .foregroundStyle(.secondary)
        }
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
            GridRow {
                Text("保存字段")
                Text("本次使用")
                Text("已保存偏好")
            }.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(CastPreferences.Field.allCases, id: \.self) { field in
                GridRow {
                    Toggle(field.title, isOn: Binding(
                        get: { tools.selectedFields.contains(field) },
                        set: { on in
                            if on { tools.selectedFields.insert(field) }
                            else { tools.selectedFields.remove(field) }
                        }
                    )).disabled(!tools.canSave)
                    Text(tools.current.describe(field))
                    if let saved = tools.saved, saved.fields.contains(field) {
                        Text(saved.values.describe(field)).foregroundStyle(.secondary)
                    } else {
                        Text("跟随全局").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.callout)
        Text("在发送页调整本次参数。保存时仅记住勾选项，应用窗口需每次重新选择。")
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            Button("保存到此设备") { tools.save() }
                .buttonStyle(.borderedProminent)
                .disabled(!tools.canSave || tools.selectedFields.isEmpty || tools.conflict)
            if let saved = tools.saved {
                Button(saved.enabled ? "停用记忆" : "重新启用") { tools.setEnabled(!saved.enabled) }
                Button("恢复全局默认") { tools.setEnabled(nil) }
            }
            Spacer()
            Button("设为全局默认") { tools.saveDefaults() }
        }
        .disabled(controller.activeTargetDevice != nil || tools.running)
    }
}
