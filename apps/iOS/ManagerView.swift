import SwiftUI
import WristCore

struct ManagerView: View {
    @EnvironmentObject private var model: ManagerModel
    @State private var deviceToRevoke: BridgeDevice?
    @State private var confirmClearAudio = false
    @State private var confirmLogout = false
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        NavigationStack {
            List {
                if model.isLoggedIn { statisticsSection }
                if model.busy {
                    HStack { ProgressView(); Text(model.activity).font(.subheadline) }
                } else if let message = model.message {
                    HStack(alignment: .top) {
                        Text(message).font(.subheadline).textSelection(.enabled)
                        Spacer()
                        Button { model.message = nil } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.borderless).accessibilityLabel("关闭结果")
                    }
                }
                if !model.isLoggedIn { connectionSection }
                if model.isLoggedIn {
                    watchSection
                    deckSection
                    mediaSection
                    serverSection
                    schedulerSection
                    deviceSection
                    connectionSection
                }
                Section("此 iPhone") {
                    Toggle("操作触感", isOn: $model.haptics)
                    LabeledContent("应用版本", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版")
                }
            }
            .navigationTitle("WristCards")
            .task {
                if model.isLoggedIn { await model.refresh(manual: false) }
            }
            .refreshable { await model.refresh() }
            .scrollDismissesKeyboard(.interactively)
            .confirmationDialog("移除此 iPhone 的登录？", isPresented: $confirmLogout, titleVisibility: .visible) {
                Button("移除本机登录", role: .destructive) { model.forgetLogin() }
            } message: {
                Text("将移除本机凭证，手表授权和本地复习记录会保留。")
            }
            .onChange(of: model.preferences) { _, updated in
                model.preferencesChanged(updated)
            }
            .alert("设备配对码", isPresented: pairingCodePresented) {
                Button("完成", role: .cancel) { model.hidePairingCode() }
            } message: {
                Text(model.pairingCode.map { "\($0)\n\n此码仅用于一次 Watch 配对。授权令牌不会通过 WatchConnectivity 发送。" } ?? "")
            }
            .confirmationDialog(
                "撤销设备授权？",
                isPresented: revokeConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button("撤销授权", role: .destructive) {
                    if let device = deviceToRevoke { Task { await model.revoke(device) } }
                    deviceToRevoke = nil
                }
                Button("取消", role: .cancel) { deviceToRevoke = nil }
            } message: {
                Text("撤销后设备不能再同步。请先核对手表没有待确认记录，目前不支持迁移到新身份。")
            }
            .confirmationDialog(
                "清除手表音频缓存？",
                isPresented: $confirmClearAudio,
                titleVisibility: .visible
            ) {
                Button("清除音频", role: .destructive) { model.clearWatchAudio() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("保留卡片和复习记录。若当前为下载全部发音，将改为点播下载，防止下次同步立即重新下载。")
            }
        }
    }

    private var pairingCodePresented: Binding<Bool> {
        Binding(get: { model.pairingCode != nil }, set: { if !$0 { model.hidePairingCode() } })
    }

    private var revokeConfirmationPresented: Binding<Bool> {
        Binding(get: { deviceToRevoke != nil }, set: { if !$0 { deviceToRevoke = nil } })
    }

    private var connectionSection: some View {
        Section("Bridge 连接") {
            TextField("HTTPS Bridge 地址", text: $model.serverURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(model.isLoggedIn || model.busy)

            if model.isLoggedIn, let account = model.account {
                LabeledContent("当前设备", value: account.credential.device_id)
                    .font(.footnote.monospaced())
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label("连接测试与刷新", systemImage: "arrow.clockwise")
                }
                .disabled(model.busy)
                Button("移除此 iPhone 登录", role: .destructive) { confirmLogout = true }
                    .disabled(model.busy)
            } else {
                TextField("设备名称", text: $model.deviceName)
                    .textInputAutocapitalization(.words)
                    .disabled(model.busy)
                SecureField("Bridge 管理密码", text: $model.password)
                    .disabled(model.busy)
                Button {
                    Task { await model.login() }
                } label: {
                    Label(model.busy ? "正在连接…" : "连接并登录", systemImage: "lock.open")
                }
                .disabled(model.busy || model.serverURL.isEmpty || model.password.isEmpty || model.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text("密码只用于本次登录请求；登录后的设备令牌保存在本机 Keychain。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var serverSection: some View {
        Section("Bridge 与 Anki 状态") {
            if let status = model.status {
                LabeledContent("Bridge 版本", value: status.version)
                LabeledContent("Anki 核心", value: status.anki_version)
                LabeledContent("上游可用", value: status.upstream ? "是" : "否")
                LabeledContent("写入已启用", value: status.write_enabled ? "是" : "否")
                if let error = status.error, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(.orange)
                }
                if !status.counts.isEmpty {
                    ForEach(status.counts.keys.sorted(), id: \.self) { key in
                        LabeledContent(key, value: String(status.counts[key, default: 0]))
                    }
                }
            } else {
                Text("尚未读取服务器状态。")
                    .foregroundStyle(.secondary)
            }
            Button {
                Task { await model.syncAnki() }
            } label: {
                Label("请求 Bridge 同步 Anki", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(model.busy)
        }
    }

    private var watchSection: some View {
        Section("Apple Watch") {
            Button {
                Task { await model.pairWatch() }
            } label: {
                Label("配对 Apple Watch", systemImage: "applewatch")
            }
            .disabled(model.busy)
            Text("配对后，手表可独立连接 Bridge 进行同步，也可离线复习。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var deckSection: some View {
        Section("Watch 牌组选择") {
            Toggle("同步全部牌组", isOn: preferenceBinding(\.allDecks))
            if model.decks.isEmpty {
                Text("未加载牌组。先运行连接测试。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if !model.preferences.allDecks {
                ForEach(model.decks) { deck in
                    Toggle(isOn: deckBinding(deck.id)) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(deck.name)
                            Text(deck.id).font(.caption2.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var mediaSection: some View {
        Section("媒体与下载偏好") {
            Picker("音频策略", selection: preferenceBinding(\.audio)) {
                ForEach(AudioPolicy.allCases, id: \.self) { policy in
                    Text(policy.title).tag(policy)
                }
            }
            Toggle("仅使用 Wi‑Fi 下载", isOn: preferenceBinding(\.wifiOnly))
            Toggle("自动同步", isOn: preferenceBinding(\.autoSync))
            Stepper(value: preferenceBinding(\.cacheMB), in: 64...2048, step: 64) {
                LabeledContent("Watch 音频上限", value: "\(model.preferences.cacheMB) MB")
            }
            LabeledContent("Bridge 媒体索引", value: "\(model.media.count) 项 · \(ByteCountFormatter.string(fromByteCount: model.mediaBytes, countStyle: .file))")
            LabeledContent("Watch 已缓存", value: model.watchSummary.map { ByteCountFormatter.string(fromByteCount: $0.cachedBytes, countStyle: .file) } ?? "尚无回报")
            Button("清除 Watch 音频缓存", role: .destructive) { confirmClearAudio = true }
        }
    }

    private var statisticsSection: some View {
        Section {
            if let summary = model.watchSummary {
                VStack(alignment: .leading, spacing: 16) {
                    Label("手表最近回报", systemImage: "applewatch").font(.headline)
                    let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
                    layout {
                        metric("今日已答", summary.completed, .teal)
                        metric("待确认", summary.pending, summary.pending > 0 ? .orange : .primary)
                        metric("已下载", summary.downloaded, .primary)
                    }
                    if let date = summary.syncedAt {
                        Text("最近同步 \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("尚未同步").font(.footnote).foregroundStyle(.secondary)
                    }
                    if let issue = summary.issue, !issue.isEmpty {
                        Label(issue, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }
                .padding(.vertical, 6)
            } else {
                Label("等待手表回报", systemImage: "applewatch").foregroundStyle(.secondary)
            }
        } footer: {
            Text("待确认记录尚未收到上游确认。下拉可刷新 Bridge 状态。")
        }
    }

    private func metric(_ label: String, _ count: Int, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(count, format: .number).font(.title2.bold().monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.65).foregroundStyle(color)
            Text(label).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label) \(count)")
    }

    private var schedulerSection: some View {
        Section("调度配置") {
            if model.decks.isEmpty {
                Text("牌组配置尚未加载。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.decks) { deck in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(deck.name)
                        Text(deck.config.fsrs ? "FSRS · \(deck.config.version)" : "SM‑2 / 非 FSRS · \(deck.config.version)")
                            .font(.caption).foregroundStyle(deck.config.fsrs ? Color.secondary : Color.orange)
                        Text("新卡上限 \(deck.config.new_limit) · 复习上限 \(deck.config.review_limit) · 日界 \(deck.config.rollover):00")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Text("iPhone 只展示 Bridge 返回的牌组参数，不更改 FSRS 设置或声称实现 Anki 全部调度规则。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var deviceSection: some View {
        Section("已授权设备") {
            if model.devices.isEmpty {
                Text("没有设备记录，或设备列表尚未刷新。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.devices) { device in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(device.name).font(.headline)
                            Spacer()
                            if device.revoked {
                                Text("已撤销").font(.caption).foregroundStyle(.secondary)
                            } else if device.device_id == model.account?.credential.device_id {
                                Text("此 iPhone").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Text(device.device_id).font(.caption2.monospaced()).foregroundStyle(.secondary)
                        if !device.revoked, device.device_id != model.account?.credential.device_id {
                            Button("撤销此设备", role: .destructive) { deviceToRevoke = device }
                                .font(.footnote)
                                .disabled(model.busy)
                        }
                    }
                }
            }
        }
    }

    private func preferenceBinding<Value>(_ keyPath: WritableKeyPath<StudyPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { model.preferences[keyPath: keyPath] },
            set: { value in
                var updated = model.preferences
                updated[keyPath: keyPath] = value
                model.preferences = updated
            }
        )
    }

    private func deckBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { model.preferences.deckIDs.contains(id) },
            set: { selected in
                var updated = model.preferences
                if selected {
                    if !updated.deckIDs.contains(id) { updated.deckIDs.append(id) }
                } else {
                    updated.deckIDs.removeAll { $0 == id }
                }
                model.preferences = updated
            }
        )
    }
}
