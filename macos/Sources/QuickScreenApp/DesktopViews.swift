import QuickScreenKit
import QuickScreenSystem
import SwiftUI

struct DesktopReceiverView: View {
    let receiver: DesktopReceiver

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("接收服务", systemImage: "rectangle.inset.filled.and.person.filled")
                .font(.title2.bold())
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("允许局域网设备检测这台 Mac", isOn: Binding(
                        get: { receiver.enabled }, set: { _ in receiver.toggle() }
                    ))
                    .toggleStyle(.switch)
                    .disabled(receiver.changing)
                    Text(receiver.changing ? "正在切换…" : receiver.status)
                        .foregroundStyle(.secondary).textSelection(.enabled)
                    Divider()
                    HStack {
                        Button("在浏览器中打开设置") { receiver.settings() }
                            .buttonStyle(.borderedProminent)
                        Button("刷新状态") { receiver.refresh() }
                            .disabled(!receiver.enabled)
                    }
                    .disabled(receiver.changing)
                }.padding(12)
            }
            Text("本版接收服务仅支持网络诊断，暂不能接收普通投屏。每次启动默认关闭，锁屏、休眠或退出会停止服务。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 464)
        .onAppear { receiver.refresh() }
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
        case .audio: return !audio ? "仅本机" : (dualAudio ? "同时输出" : "接收端")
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
