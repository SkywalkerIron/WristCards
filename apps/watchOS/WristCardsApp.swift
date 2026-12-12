import SwiftUI
import WatchKit
import WristCore

@main
struct WristCardsWatchApp: App {
    @StateObject private var model = StudyModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                Group {
                    if model.paired { Dashboard() }
                    else { PairWatch() }
                }
                .environmentObject(model)
            }
            .environmentObject(model)
            .onAppear {
                model.active = phase == .active
                model.automatic()
            }
            .onChange(of: phase) { _, next in
                model.active = next == .active
                if next == .active { model.automatic() }
                if next == .background && model.preferences.autoSync {
                    WKApplication.shared().scheduleBackgroundRefresh(
                        withPreferredDate: Date().addingTimeInterval(3600), userInfo: nil
                    ) { _ in }
                }
            }
        }
        .backgroundTask(.appRefresh) { _ in
            if await model.preferences.autoSync { await model.synchronize(background: true) }
        }
    }
}

private struct Dashboard: View {
    @EnvironmentObject var model: StudyModel
    var body: some View {
        List {
            HStack {
                Label("今日已答", systemImage: "checkmark.circle.fill").foregroundStyle(.mint)
                Spacer()
                Text("\(model.totalCompleted)").font(.headline.monospacedDigit())
            }
            .font(.footnote).listRowBackground(Color.clear)
            .accessibilityElement(children: .combine)
            HStack(spacing: 3) {
                Counter(label: "复习", count: model.selectedStats.reduce(0) { $0 + $1.due_review }, color: .mint)
                Counter(label: "学习", count: model.selectedStats.reduce(0) { $0 + $1.due_learning }, color: .orange)
                Counter(label: "新卡", count: model.selectedStats.reduce(0) { $0 + $1.due_new }, color: .cyan)
            }.listRowBackground(Color.clear)
            NavigationLink { StudySession(deckID: nil) } label: {
                Label(model.remaining > 0 ? "继续复习" : "查看待学", systemImage: "play.fill")
                    .font(.headline).foregroundStyle(.black)
            }
            .listRowBackground(Capsule().fill(Color.mint))
            .disabled(!model.dbReady || model.pairing || model.syncing && model.downloaded == 0)
            NavigationLink { DecksView() } label: { Label("牌组", systemImage: "rectangle.stack") }
            NavigationLink { Statistics() } label: { Label("今日统计", systemImage: "chart.bar") }
            NavigationLink { SyncView() } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Label(model.syncing ? "同步中" : "同步 · \(model.networkLabel)",
                          systemImage: model.online == false ? "wifi.slash" : "arrow.triangle.2.circlepath")
                    Text(model.conflicts.isEmpty ? "待确认 \(model.pending)" : "待确认 \(model.pending) · 冲突 \(model.conflicts.count)")
                        .foregroundStyle(model.conflicts.isEmpty ? Color.secondary : .orange)
                    if let date = model.lastSync { Text(date, style: .relative).foregroundStyle(.secondary) }
                    else { Text("尚未同步").foregroundStyle(.secondary) }
                }.font(.footnote)
            }
            NavigationLink { InteractionSettings() } label: {
                Label("交互与触感", systemImage: "hand.tap")
            }
            if let issue = model.issue { Text(issue).font(.footnote).foregroundStyle(.orange) }
        }
        .navigationTitle("WristCards")
    }
}

private struct Counter: View {
    let label: String
    let count: Int
    let color: Color
    var body: some View {
        VStack {
            Text("\(count)").font(.title2.bold().monospacedDigit()).foregroundStyle(color)
                .minimumScaleFactor(0.45).lineLimit(1)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }
}

private struct DecksView: View {
    @EnvironmentObject var model: StudyModel
    var body: some View {
        List {
            ForEach(model.decks) { deck in
                let path = deck.name.components(separatedBy: "::")
                let stats = model.totals.first { $0.deck_id == deck.id }
                let selected = model.preferences.includes(deck.id)
                NavigationLink { StudySession(deckID: deck.id) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        if path.count > 1 {
                            Text(path.dropLast().joined(separator: " › ")).font(.caption2).foregroundStyle(.secondary)
                        }
                        Text(path.last ?? deck.name).font(.headline)
                        if !deck.config.fsrs { Text("SM-2 · 暂不支持").foregroundStyle(.orange) }
                        else if !selected { Text("未选择下载").foregroundStyle(.secondary) }
                        else if let stats {
                            Text("复习 \(stats.due_review) · 学习 \(stats.due_learning) · 新卡 \(stats.due_new)")
                            Text("已存 \(stats.card_count) · 音频 \(model.cachedCount[deck.id] ?? 0)/\(model.libraryCount[deck.id] ?? 0)")
                                .foregroundStyle(.secondary)
                            let exclusions = model.exclusions[deck.id] ?? [:]
                            ForEach(exclusions.keys.sorted(), id: \.self) { reason in
                                Text("跳过 \(exclusions[reason] ?? 0) · \(reason)").foregroundStyle(.orange)
                            }
                        }
                    }.font(.caption)
                }.disabled(!selected || !deck.config.fsrs || model.pairing || !model.dbReady)
            }
        }.navigationTitle("牌组")
    }
}

private struct InteractionSettings: View {
    @EnvironmentObject var model: StudyModel
    @AppStorage("swipeReveal") private var swipeReveal = true
    var body: some View {
        List {
            Section {
                Toggle("触感反馈", isOn: $model.haptics)
                Toggle("左滑翻卡", isOn: $swipeReveal)
            } footer: {
                Text("轻点题面显示答案，轻点答案上方可再看题目。滑动不会评分。")
            }
            Text("开启触感后，评分保存到手表时会有提示。自动同步保持安静。")
                .font(.footnote).foregroundStyle(.secondary)
        }.navigationTitle("交互与触感")
    }
}

private struct CardPress: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.72 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct StudySession: View {
    @EnvironmentObject var model: StudyModel
    let deckID: String?
    @AppStorage("swipeReveal") private var swipeReveal = true
    @State private var started = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 8) {
                    sessionProgress.id("top")
                    if let issue = model.studyError {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    if let card = model.card {
                        content(card, token: model.interaction.presentation)
                            .id(model.interaction.presentation)
                    } else if started {
                        endPanel
                    }
                    if let last = model.lastReview, let rating = Rating(rawValue: last.event.rating) {
                        Button { model.undo(last.event.event_id) } label: {
                            Label("撤销「\(rating.title)」", systemImage: "arrow.uturn.backward")
                                .font(.footnote).frame(minHeight: 36)
                        }.accessibilityHint("撤销上一张卡片尚未发送的评分")
                    }
                }.padding(.horizontal, 3)
            }
            .onChange(of: model.interaction.presentation) { _, _ in proxy.scrollTo("top", anchor: .top) }
            .onChange(of: model.interaction.showingAnswer) { _, visible in
                if visible { proxy.scrollTo("top", anchor: .top) }
            }
            .onChange(of: model.studyError) { _, text in
                if text != nil { proxy.scrollTo("top", anchor: .top) }
            }
            .onChange(of: model.syncing) { _, busy in
                if !busy && model.card == nil && model.reviewed == 0 && model.studyError == nil {
                    model.next()
                }
            }
        }
        .onAppear {
            if !started { model.begin(deck: deckID); started = true }
        }
        .onDisappear { model.finish(); started = false }
    }

    private var sessionProgress: some View {
        VStack(spacing: 4) {
            HStack {
                Text("已答 \(model.reviewed)").foregroundStyle(.mint)
                Spacer()
                Text("待学 \(model.available)").foregroundStyle(.secondary)
            }.font(.caption2.monospacedDigit())
            if model.reviewed + model.available > 0 {
                ProgressView(value: Double(model.reviewed), total: Double(model.reviewed + model.available))
                    .progressViewStyle(.linear).tint(.mint)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: model.reviewed)
                    .accessibilityHidden(true)
            }
        }.accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func content(_ card: Card, token: UUID) -> some View {
        if let reason = card.unsupported, !reason.isEmpty {
            Text(reason).foregroundStyle(.orange)
        } else if model.interaction.showingAnswer {
            Button { model.hideAnswer(token) } label: {
                Label("再看题目", systemImage: "arrow.uturn.backward.circle")
                    .font(.footnote).foregroundStyle(.mint)
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(CardPress())
            card.styledText(front: false).font(.body)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            audioButtons(card)
            ratingGrid(token)
        } else {
            let prompt = Button {
                reveal(token)
            } label: {
                VStack(spacing: 12) {
                    card.styledText(front: true).font(.title2.bold())
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 54)
                    Label("显示答案", systemImage: "rectangle.on.rectangle")
                        .font(.headline).foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.mint, in: Capsule())
                }
                .padding(.top, 10).padding(.horizontal, 5).padding(.bottom, 5)
                .background(Color.mint.opacity(0.11), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(CardPress())
            .accessibilityHint("显示答案和四种评分，不会提交记录")
            if swipeReveal {
                prompt.simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { value in
                    if StudyInteraction.isRevealSwipe(x: Double(value.translation.width), y: Double(value.translation.height)) {
                        reveal(token)
                    }
                })
            } else {
                prompt
            }
            audioButtons(card)
        }
    }

    private func reveal(_ token: UUID) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { model.reveal(token) }
    }

    @ViewBuilder
    private func audioButtons(_ card: Card) -> some View {
        if model.preferences.audio != .none {
            ForEach(Array(card.audio.enumerated()), id: \.offset) { index, id in
                Button { model.pronounce(id) } label: {
                    HStack {
                        if model.loadingAudio == id {
                            ProgressView().controlSize(.small)
                            Text("正在载入")
                        } else {
                            Label(card.audio.count > 1 ? "发音 \(index + 1)" : "播放发音",
                                  systemImage: "speaker.wave.2.fill")
                        }
                    }.font(.footnote).frame(minHeight: 36)
                }
                .tint(.cyan).disabled(model.loadingAudio != nil)
                .accessibilityLabel(model.loadingAudio == id ? "发音载入中" : "播放发音 \(index + 1)")
            }
        }
    }

    private func ratingGrid(_ token: UUID) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: size.isAccessibilitySize ? 1 : 2)
        return LazyVGrid(columns: columns, spacing: 7) {
            ForEach(Rating.allCases, id: \.rawValue) { rating in
                if let result = model.interaction.options[rating] {
                    Button { model.rate(rating, token: token) } label: {
                        VStack(spacing: 2) {
                            Text(rating.title).font(.headline).foregroundStyle(rating.tint)
                            Text(interval(result)).font(.caption2.monospacedDigit()).foregroundStyle(.white)
                        }
                        .padding(.vertical, 5).frame(maxWidth: .infinity, minHeight: 52)
                        .background(rating.tint.opacity(0.19), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(CardPress())
                    .accessibilityLabel("\(rating.title)，预计 \(interval(result)) 后复习")
                }
            }
        }
    }

    @ViewBuilder
    private var endPanel: some View {
        if model.studyError != nil {
            Button("重新载入") { model.reloadStudy() }
        } else if model.syncing && model.reviewed == 0 {
            ProgressView("正在同步")
            Button("刷新待学") { model.next() }
        } else {
            Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.mint)
            Text(model.reviewed > 0 ? "本轮完成" : "暂无待学卡片").font(.headline)
            if model.reviewed > 0 {
                Text("本机已保存 \(model.reviewed) 条").font(.footnote)
                Text("全部待确认 \(model.pending) 条").font(.caption2).foregroundStyle(.secondary)
            }
        }
        Button("结束") { dismiss() }.buttonStyle(.borderedProminent).tint(.mint).foregroundStyle(.black)
    }

    private func interval(_ value: ReviewOutcome) -> String {
        if value.state.queue == 1, let last = value.state.last {
            let seconds = max(0, value.state.due / 1000 - last / 1000)
            if seconds < 60 { return "\(seconds) 秒" }
            if seconds % 60 != 0 { return "\(seconds / 60) 分 \(seconds % 60) 秒" }
            return "\(seconds / 60) 分钟"
        }
        return "\(value.interval_days) 天"
    }
}

private extension Card {
    struct Run: Decodable { let text: String; let bold: Bool; let italic: Bool }
    struct Contents: Decodable { let front_runs: [Run]?; let back_runs: [Run]? }
    func styledText(front isFront: Bool) -> Text {
        let contents = try? JSONDecoder().decode(Contents.self, from: Data(raw.utf8))
        guard let runs = isFront ? contents?.front_runs : contents?.back_runs else {
            return Text(verbatim: isFront ? front : back)
        }
        var result = AttributedString()
        for run in runs {
            var span = AttributedString(run.text)
            var intent: InlinePresentationIntent = []
            if run.bold { intent.insert(.stronglyEmphasized) }
            if run.italic { intent.insert(.emphasized) }
            span.inlinePresentationIntent = intent
            result.append(span)
        }
        return Text(result)
    }
}

private extension Rating {
    var title: String { ["重来","困难","良好","简单"][rawValue-1] }
    var tint: Color { [.red,.orange,.mint,.cyan][rawValue-1] }
}

private struct Statistics: View {
    @EnvironmentObject var model: StudyModel
    var body: some View {
        let totals = model.totals
        List {
            LabeledContent("今日完成", value: "\(model.totalCompleted)")
            LabeledContent("重来", value: "\(totals.reduce(0) { $0 + $1.today_again })")
            LabeledContent("困难", value: "\(totals.reduce(0) { $0 + $1.today_hard })")
            LabeledContent("良好", value: "\(totals.reduce(0) { $0 + $1.today_good })")
            LabeledContent("简单", value: "\(totals.reduce(0) { $0 + $1.today_easy })")
            LabeledContent("学习时间", value: "\(totals.reduce(Int64(0)) { $0 + $1.today_duration_ms } / 1000) 秒")
            LabeledContent("剩余", value: "\(model.remaining)")
            Section("本机累计") {
                LabeledContent("已下载", value: "\(model.downloaded)")
                LabeledContent("待确认", value: "\(model.pending)")
                LabeledContent("已同步上游", value: "\(totals.reduce(0) { $0 + $1.synced_events })")
            }
        }.navigationTitle("今日统计")
    }
}

private struct SyncView: View {
    @EnvironmentObject var model: StudyModel
    @State private var confirmClear = false
    var body: some View {
        List {
            Button { Task { await model.synchronize(manual: true) } } label: {
                if model.syncing {
                    HStack { ProgressView().controlSize(.small); Text("正在同步") }
                } else {
                    Label("立即同步", systemImage: "arrow.triangle.2.circlepath")
                }
            }.disabled(model.syncing || model.pairing)
            if model.syncResult == .success {
                Label("同步完成", systemImage: "checkmark.circle.fill").foregroundStyle(.mint)
            } else if model.syncResult == .pending {
                Text("已连接，尚未获上游确认").foregroundStyle(.orange)
            } else if model.syncResult == .failure {
                Text("同步需要处理").foregroundStyle(.orange)
            }
            Text(model.networkLabel)
            if let last = model.lastSync { Text(last.formatted(date: .abbreviated, time: .shortened)) }
            else { Text("尚未同步") }
            Text("数据库 · " + (model.dbReady ? "已打开" : "不可用"))
            Text("待确认 \(model.pending) 条")
            if model.connectedUpstream == false { Text("上游写入未启用").foregroundStyle(.orange) }
            if let issue = model.issue { Text(issue).foregroundStyle(.orange) }
            Section("音频") {
                if model.audioTotal > 0 {
                    ProgressView(value: Double(min(model.audioCount, model.audioTotal)), total: Double(model.audioTotal))
                        .progressViewStyle(.linear).tint(.cyan).accessibilityLabel("音频下载进度")
                }
                Text("\(model.audioCount) / \(model.audioTotal) · \(model.audioBytes / 1_048_576) MB")
                Button("清理发音缓存", role: .destructive) { confirmClear = true }
                    .disabled(model.syncing)
            }
            if !model.conflicts.isEmpty {
                Section("需处理 · 保留原记录") {
                    ForEach(model.conflicts) { item in
                        VStack(alignment: .leading) {
                            Text(item.event.card_id).font(.caption)
                            Text(item.reason ?? item.status.rawValue).foregroundStyle(.orange)
                            Text(Date(timeIntervalSince1970: Double(item.event.reviewed_at)/1000), style: .date)
                        }
                    }
                }
            }
            NavigationLink("重新配对") { PairWatch() }
        }.font(.footnote).navigationTitle("同步")
        .confirmationDialog("清理后离线时无法播放", isPresented: $confirmClear) {
            Button("清理音频", role: .destructive) {
                Task { do { try await model.clearAudio() } catch { model.issue = error.localizedDescription } }
            }
        }
    }
}

private struct PairWatch: View {
    @EnvironmentObject var model: StudyModel
    @State private var server = ""
    @State private var code = ""
    var body: some View {
        List {
            Text("在 iPhone 上发送配置，或在此输入服务地址和一次性配对码。").font(.footnote)
            TextField("https://", text: $server)
            SecureField("配对码", text: $code)
            Button(model.pairing ? "连接中…" : "连接") {
                Task { await model.configure(.init(server: server, code: code, preferences: model.preferences), manual: true) }
            }.disabled(model.pairing || server.isEmpty || code.isEmpty)
            if let issue = model.issue { Text(issue).font(.footnote).foregroundStyle(.orange) }
        }.navigationTitle("连接手表")
    }
}
