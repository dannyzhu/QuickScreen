import AppKit
import CoreGraphics
import QuickScreenKit
import QuickScreenSystem
import SwiftUI

struct WindowPickerSheet: View {
    @Bindable var container: AppContainer
    @Environment(\.dismiss) private var dismiss

    @State private var searchText: String = ""
    @State private var selectedAppFilter: String? = nil
    @State private var pendingWindowID: UInt32? = nil
    @State private var thumbnails: [UInt32: CGImage] = [:]
    @State private var isLoading: Bool = false

    private var castController: CastController { container.castController }

    private var distinctApps: [(appName: String, pid: Int32, count: Int)] {
        var counts: [String: (pid: Int32, count: Int)] = [:]
        for win in castController.shareableWindows {
            let key = win.appName.isEmpty ? "其他应用" : win.appName
            if let existing = counts[key] {
                counts[key] = (existing.pid, existing.count + 1)
            } else {
                counts[key] = (win.owningPID, 1)
            }
        }
        return counts
            .map { (appName: $0.key, pid: $0.value.pid, count: $0.value.count) }
            .sorted { $0.appName.localizedStandardCompare($1.appName) == .orderedAscending }
    }

    private var filteredWindows: [ShareableWindowInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return castController.shareableWindows.filter { win in
            if let appFilter = selectedAppFilter {
                let winApp = win.appName.isEmpty ? "其他应用" : win.appName
                if winApp != appFilter { return false }
            }
            if query.isEmpty { return true }
            return win.appName.lowercased().contains(query)
                || win.title.lowercased().contains(query)
                || win.bundleIdentifier.lowercased().contains(query)
        }
    }

    private var pendingWindow: ShareableWindowInfo? {
        guard container.hasScreenRecordingPermission, let id = pendingWindowID else { return nil }
        return castController.shareableWindows.first(where: { $0.id == id })
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            if container.hasScreenRecordingPermission {
                filterBar
                Divider()
            }
            contentArea
            Divider()
            footerBar
        }
        .frame(width: 680, height: 460)
        .onAppear {
            pendingWindowID = castController.selectedWindowID
            container.refreshPermissions()
        }
        .task(id: container.hasScreenRecordingPermission) {
            guard container.hasScreenRecordingPermission else {
                thumbnails.removeAll()
                return
            }
            await reloadWindowsAndThumbnails()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "macwindow.on.rectangle")
                .font(.title2)
                .foregroundStyle(.blue)

            VStack(alignment: .leading, spacing: 2) {
                Text("选择要共享的应用窗口")
                    .font(.headline)
                Text("画面仅此窗口，声音来自所选整个应用；其他应用、通知与桌面保持私密")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                Task { await reloadWindowsAndThumbnails() }
            } label: {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 14, height: 14)
                } else {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isLoading || !container.hasScreenRecordingPermission)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: - Search & App Filter Pills

    private var filterBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("搜索应用名称或窗口标题…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
            )

            if !distinctApps.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        appFilterPill(
                            title: "全部 (\(castController.shareableWindows.count))",
                            icon: nil,
                            isSelected: selectedAppFilter == nil
                        ) {
                            selectedAppFilter = nil
                        }

                        ForEach(distinctApps, id: \.appName) { item in
                            appFilterPill(
                                title: item.count > 1 ? "\(item.appName) (\(item.count))" : item.appName,
                                icon: ShareableWindowEnumerator.appIcon(forPID: item.pid),
                                isSelected: selectedAppFilter == item.appName
                            ) {
                                selectedAppFilter = (selectedAppFilter == item.appName) ? nil : item.appName
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func appFilterPill(
        title: String,
        icon: NSImage?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 14, height: 14)
                }
                Text(title)
                    .font(.caption)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(isSelected ? Color.accentColor : Color.secondary.opacity(0.12))
            )
            .foregroundStyle(isSelected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Thumbnail Grid

    @ViewBuilder
    private var contentArea: some View {
        if !container.hasScreenRecordingPermission {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.shield")
                    .font(.system(size: 34))
                    .foregroundStyle(.orange)
                Text("需要「屏幕录制」权限以预览和捕获应用窗口")
                    .font(.subheadline.weight(.medium))
                HStack(spacing: 10) {
                    Button("申请录屏权限") {
                        container.requestScreenRecording()
                    }
                    .buttonStyle(.borderedProminent)
                    Button("重新检测") {
                        container.refreshPermissions()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isLoading && castController.shareableWindows.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在获取可共享窗口缩略图…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredWindows.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "macwindow")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text(searchText.isEmpty ? "当前没有可共享的应用窗口" : "没有匹配「\(searchText)」的窗口")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("刷新窗口列表") {
                    Task { await reloadWindowsAndThumbnails() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 196, maximum: 215), spacing: 14)],
                    spacing: 14
                ) {
                    ForEach(filteredWindows) { window in
                        WindowThumbnailCard(
                            window: window,
                            thumbnail: thumbnails[window.id],
                            appIcon: ShareableWindowEnumerator.appIcon(forPID: window.owningPID),
                            isSelected: pendingWindowID == window.id,
                            onSelect: { pendingWindowID = window.id },
                            onDoubleClick: { confirmSelection(window) }
                        )
                    }
                }
                .padding(16)
            }
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 12) {
            if let chosen = pendingWindow {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.green)
                        .font(.caption)
                    Text("已选：\(chosen.appName) · \(chosen.displayTitle) (\(chosen.width)×\(chosen.height))")
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
            } else if container.hasScreenRecordingPermission {
                Text("单击预览卡片选择窗口，双击可直接确认")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("取消") {
                // Cancelling MUST NOT alter committed selectedMode or active privacy copy!
                container.autoStartCastAfterWindowSelection = false
                container.windowPickerSwitchActiveSession = false
                container.windowPickerLockedDeviceID = nil
                dismiss()
            }

            Button(container.autoStartCastAfterWindowSelection ? "确认并开始投屏" : "确认选择") {
                if let chosen = pendingWindow {
                    confirmSelection(chosen)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(pendingWindow == nil)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: - Actions

    private func reloadWindowsAndThumbnails() async {
        isLoading = true
        defer { isLoading = false }

        container.refreshPermissions()
        guard container.hasScreenRecordingPermission else { return }
        await castController.refreshShareableWindows()
        guard !Task.isCancelled, container.hasScreenRecordingPermission else { return }

        if let current = pendingWindowID,
           !castController.shareableWindows.contains(where: { $0.id == current }) {
            pendingWindowID = castController.shareableWindows.first?.id
        } else if pendingWindowID == nil {
            pendingWindowID = castController.selectedWindowID ?? castController.shareableWindows.first?.id
        }

        let ids = castController.shareableWindows.map(\.id)
        let captured = await WindowThumbnailCapturer.captureThumbnails(for: ids, width: 320, height: 180)
        guard !Task.isCancelled, container.hasScreenRecordingPermission else { return }
        thumbnails = captured
    }

    private func confirmSelection(_ window: ShareableWindowInfo) {
        let shouldAutoStart = container.autoStartCastAfterWindowSelection
        let shouldSwitchActive = container.windowPickerSwitchActiveSession
        let lockedDeviceID = container.windowPickerLockedDeviceID

        container.autoStartCastAfterWindowSelection = false
        container.windowPickerSwitchActiveSession = false
        container.windowPickerLockedDeviceID = nil
        dismiss()

        Task {
            if castController.isCasting {
                await castController.selectShareableWindow(window)
                if shouldSwitchActive && castController.selectedMode != .appWindow {
                    await castController.switchMode(to: .appWindow)
                }
            } else {
                castController.selectedMode = .appWindow
                await castController.selectShareableWindow(window)
                if shouldAutoStart {
                    // Strict target lock: resolve ONLY the locked device ID (or offline favorite matching it),
                    // NEVER silently connect to another TV if the chosen TV went offline!
                    if let target = container.discovery.resolveLockedDevice(id: lockedDeviceID) {
                        await container.connect(to: target)
                    } else if let fav = container.discovery.offlineFavorites.first(where: { $0.id == lockedDeviceID }) {
                        await container.connect(to: fav.toDiscoveredDevice())
                    } else {
                        container.uiAlertMessage = "原目标电视已离线，已取消窗口投屏，请重新选择目标电视。"
                    }
                }
            }
        }
    }
}

private struct WindowThumbnailCard: View {
    let window: ShareableWindowInfo
    let thumbnail: CGImage?
    let appIcon: NSImage?
    let isSelected: Bool
    let onSelect: () -> Void
    let onDoubleClick: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.black.opacity(0.85))
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay {
                        if let thumbnail {
                            Image(decorative: thumbnail, scale: 1.0)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                        } else if let appIcon {
                            Image(nsImage: appIcon)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 40, height: 40)
                                .opacity(0.85)
                        } else {
                            Image(systemName: "macwindow")
                                .font(.title)
                                .foregroundStyle(.secondary)
                        }
                    }

                HStack(spacing: 4) {
                    Text("\(window.width)×\(window.height)")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.65), in: Capsule())

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.white, Color.accentColor)
                    }
                }
                .padding(6)
            }

            HStack(spacing: 6) {
                if let appIcon {
                    Image(nsImage: appIcon)
                        .resizable()
                        .frame(width: 18, height: 18)
                } else {
                    Image(systemName: "app.dashed")
                        .frame(width: 18, height: 18)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(window.appName.isEmpty ? "应用窗口" : window.appName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text(window.displayTitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 2)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.2), lineWidth: isSelected ? 2 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            onDoubleClick()
        }
        .onTapGesture(count: 1) {
            onSelect()
        }
    }
}
