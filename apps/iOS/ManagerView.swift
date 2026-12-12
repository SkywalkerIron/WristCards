import SwiftUI
import WristCore

struct ManagerView: View {
    @EnvironmentObject private var model: ManagerModel
    @State private var deviceToRevoke: BridgeDevice?
    @State private var confirmClearAudio = false
    @State private var restoreRow: JournalRow?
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
                    if let conflict = model.conflictingProfile, let remote = conflict.preferences {
                        Section("设置有冲突") {
                            Text("手机 · " + settingsDescription(model.preferences))
                            Text("服务器 v\(conflict.revision) · " + settingsDescription(remote))
                            Button("使用服务器设置") { Task { await model.resolveProfile(usePhone: false) } }
                            Button("用手机设置覆盖此版本", role: .destructive) {
                                Task { await model.resolveProfile(usePhone: true) }
                            }
                        }.disabled(model.busy)
                    }
                    watchSection
                    deckSection.disabled(model.busy || !model.profileReady)
                    mediaSection.disabled(model.busy || !model.profileReady)
                    journalSection
                    serverSection
                    schedulerSection
                    deviceSection
                    connectionSection
                }
                Section("此 iPhone") {
                    if model.isLoggedIn {
                        Toggle("操作触感", isOn: preferenceBinding(\.managerHaptics))
                            .disabled(model.busy || !model.profileReady)
                    }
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

    private func settingsDescription(_ value: StudyPreferences) -> String {
        let scope = value.allDecks ? "全部牌组" : "已选 \(value.deckIDs.count) 个牌组"
        let sound = value.muted ? "静音" : "音量 \(Int(value.volume * 100))%"
        return "\(scope) · \(sound)"
    }

    private var journalSection: some View {
        Section("同步记录与恢复") {
            NavigationLink("逐卡复习明细 · \(model.reviews.count)") {
                List(model.reviews, id: \.event.event_id) { review in
                    ReviewLine(review: review)
                }
                .navigationTitle("复习明细")
                .refreshable { await model.refresh(manual: false) }
            }
            NavigationLink("查看同步记录 · \(model.history.count)") {
                List {
                    ForEach(model.history) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(Date(timeIntervalSince1970: Double(row.at) / 1000), format: .dateTime.month().day().hour().minute().second())
                            Text(["watch_report":"手表回报", "watch_sync":"手表同步", "watch_failed":"手表同步失败",
                                  "phone_setup":"手机发送设置", "phone_sync":"手机请求同步",
                                  "anki_started":"开始同步 Anki", "anki_finished":"Anki 请求结束",
                                  "checkpoint":"已检查同步前备份", "anki_failed":"Anki 同步失败"][row.kind] ?? row.kind)
                            if let completed = row.completed, let pending = row.pending, row.kind.hasPrefix("watch") {
                                Text("当日已答 \(completed) · 待确认 \(pending)")
                            }
                            Text("设置 v\(row.profile_revision) · 数据修订 \(row.feed_revision)")
                                .font(.caption).foregroundStyle(.secondary)
                            if let snapshot = row.preferences {
                                Text(snapshot.allDecks ? "全部牌组" : "已选 \(snapshot.deckIDs.count) 个牌组")
                                    .font(.caption)
                                Button("恢复这版设置") { restoreRow = row }
                                    .buttonStyle(.borderless)
                                    .disabled(model.busy || !model.profileReady)
                            }
                        }
                    }
                    if !model.history.isEmpty {
                        Button("更早的记录") { Task { await model.loadEarlier() } }.disabled(model.busy)
                    }
                }.navigationTitle("同步记录")
                .confirmationDialog("恢复手表设置？", isPresented: Binding(
                    get: { restoreRow != nil }, set: { if !$0 { restoreRow = nil } }
                ), titleVisibility: .visible, presenting: restoreRow) { row in
                    Button("确认恢复 v\(row.profile_revision)", role: .destructive) {
                        guard var saved = row.preferences else { return }
                        saved.clearAudioID = model.preferences.clearAudioID
                        model.preferencesChanged(saved)
                    }.disabled(model.busy || !model.profileReady)
                } message: { row in
                    if let saved = row.preferences {
                        Text(settingsDescription(saved) + "。将替换当前设置，保留复习记录。")
                    }
                }
            }
            Text("恢复设置不会回滚 Anki 评分。重装前请在手表同步，核对待确认数量为 0、无冲突，并核对最近回报。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var mediaSection: some View {
        Section("媒体与下载偏好") {
            Picker("音频策略", selection: preferenceBinding(\.audio)) {
                ForEach(AudioPolicy.allCases, id: \.self) { policy in
                    Text(policy.title).tag(policy)
                }
            }
            Toggle("手表静音", isOn: preferenceBinding(\.muted))
            Toggle("跟随牌组自动发音", isOn: preferenceBinding(\.autoplay))
                .disabled(model.preferences.muted || model.preferences.audio == .none)
            LabeledContent("发音音量", value: model.preferences.volume.formatted(.percent))
            Slider(value: preferenceBinding(\.volume), in: 0...1, step: 0.05) {
                Text("发音音量")
            }
            Text("静音时仍按下载策略缓存 MP3。自动发音只播放当前面，且须由 Anki 牌组允许。")
                .font(.footnote).foregroundStyle(.secondary)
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
                        metric("当日已答", summary.completed, .teal)
                        metric("待确认", summary.pending, summary.pending > 0 ? .orange : .primary)
                        metric("已下载", summary.downloaded, .primary)
                    }
                    if let at = summary.entry?.at {
                        let date = Date(timeIntervalSince1970: Double(at) / 1000)
                        Text("回报时间 \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.footnote).foregroundStyle(.secondary)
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
                model.preferencesChanged(updated)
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
                model.preferencesChanged(updated)
            }
        )
    }
}


private struct ReviewLine: View {
    let review: ArchivedReview

    private var label: String {
        switch review.status {
        case .accepted: return "Bridge 已接收"
        case .applied: return "已写入副本"
        case .synced_upstream: return "Anki 已确认"
        case .conflict: return "冲突"
        case .rejected: return "已拒绝"
        }
    }

    var body: some View {
        let event = review.event
        let seconds = Double(event.duration_ms) / 1000
        let rating = [1: "重来", 2: "困难", 3: "良好", 4: "简单"][event.rating] ?? "未知"
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(rating).bold()
                Text("\(seconds, specifier: "%.2f") 秒").monospacedDigit()
                Spacer()
                Text(label).font(.caption)
                    .foregroundStyle(review.status == .synced_upstream ? Color.teal : Color.orange)
            }
            Text("卡片 \(event.card_id)").font(.caption.monospaced()).textSelection(.enabled)
            Text(Date(timeIntervalSince1970: Double(event.reviewed_at) / 1000),
                 format: .dateTime.year().month().day().hour().minute().second())
            Text("间隔 \(event.base_scheduler_state.interval) → \(event.resulting_scheduler_state.interval) 天")
            if let reason = review.reason { Text(reason).foregroundStyle(.orange) }
        }.font(.subheadline)
    }
}
