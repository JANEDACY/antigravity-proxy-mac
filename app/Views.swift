import SwiftUI
import AppKit

enum DashboardTab: String, CaseIterable, Identifiable {
    case overview = "概览与启动"
    case tokens = "Token 与缓存"
    case settings = "代理设置"
    case logs = "实时日志"
    case patchGuard = "Patch Guard"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .overview: return "bolt.shield"
        case .tokens: return "gauge.with.dots.needle.67percent"
        case .settings: return "slider.horizontal.3"
        case .logs: return "list.bullet.rectangle"
        case .patchGuard: return "arrow.triangle.2.circlepath"
        }
    }
}

@MainActor
final class NavigationState: ObservableObject {
    @Published var selectedTab: DashboardTab = .overview
}

struct DashboardView: View {
    @ObservedObject var proxyManager: ProxyManager
    @ObservedObject var runtimeManager: RuntimeManager
    @ObservedObject var tokenManager: TokenUsageManager
    @ObservedObject var navState: NavigationState
    @State private var launchAlertMessage: String?

    var body: some View {
        NavigationSplitView {
            List(DashboardTab.allCases, selection: $navState.selectedTab) { tab in
                Label(tab.rawValue, systemImage: tab.icon)
                    .tag(tab)
            }
            .listStyle(.sidebar)
            .frame(minWidth: 165)
        } detail: {
            Group {
                switch navState.selectedTab {
                case .overview:
                    OverviewTab(
                        proxyManager: proxyManager,
                        runtimeManager: runtimeManager,
                        tokenManager: tokenManager,
                        navState: navState,
                        launchAlertMessage: $launchAlertMessage
                    )
                case .tokens:
                    TokenUsageTab(tokenManager: tokenManager)
                case .settings:
                    SettingsTab(proxyManager: proxyManager)
                case .logs:
                    LogsTab(proxyManager: proxyManager)
                case .patchGuard:
                    PatchGuardTab(runtimeManager: runtimeManager)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)
        }
        .frame(minWidth: 780, minHeight: 560)
        .alert("启动提示", isPresented: Binding(
            get: { launchAlertMessage != nil },
            set: { if !$0 { launchAlertMessage = nil } }
        )) {
            Button("确定", role: .cancel) { launchAlertMessage = nil }
        } message: {
            Text(launchAlertMessage ?? "")
        }
    }
}

struct OverviewTab: View {
    @ObservedObject var proxyManager: ProxyManager
    @ObservedObject var runtimeManager: RuntimeManager
    @ObservedObject var tokenManager: TokenUsageManager
    @ObservedObject var navState: NavigationState
    @Binding var launchAlertMessage: String?
    @State private var isLaunching = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Antigravity Proxy for macOS")
                            .font(.title2.bold())
                        Text("免 TUN 透明代理（校内 VPN 兼容）· 实时 Token 与缓存统计")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    StatusPill(
                        title: proxyManager.config.enabled ? "代理已启用" : "代理已暂停",
                        color: proxyManager.config.enabled ? .green : .orange
                    )
                }

                if runtimeManager.instanceInfo.originalRunning {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("原版 /Applications/Antigravity.app 正在运行中（PID: \(runtimeManager.instanceInfo.originalPids.map(String.init).joined(separator: ", "))）。受 Electron 单实例锁限制，如需切换代理版请先完全退出原版。")
                            .font(.callout)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                GroupBox("当前运行与 Runtime 状态") {
                    VStack(alignment: .leading, spacing: 10) {
                        LabeledRow(label: "当前配置", value: "\(proxyManager.config.type.displayName) · \(proxyManager.config.host):\(proxyManager.config.port)")
                        LabeledRow(label: "Runtime 副本", value: runtimeManager.syncState.summaryText)
                        LabeledRow(label: "运行实例", value: instanceSummary)

                        HStack(spacing: 10) {
                            Button {
                                isLaunching = true
                                Task {
                                    let (ok, msg) = await runtimeManager.launchProxiedAntigravity(config: proxyManager.config)
                                    isLaunching = false
                                    if !ok {
                                        launchAlertMessage = msg
                                    } else {
                                        proxyManager.statusMessage = msg
                                    }
                                }
                            } label: {
                                Label(isLaunching ? "正在准备启动..." : "启动代理版 Antigravity", systemImage: "play.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isLaunching || runtimeManager.instanceInfo.originalRunning)

                            Button {
                                Task { await runtimeManager.syncRuntime() }
                            } label: {
                                Label("同步 / 重签 Runtime", systemImage: "arrow.triangle.2.circlepath")
                            }

                            Button {
                                Task { await proxyManager.checkConnectivity() }
                            } label: {
                                Label(proxyManager.isCheckingConnectivity ? "检测中..." : "检测出口 IP 与连通性", systemImage: "network")
                            }
                            .disabled(proxyManager.isCheckingConnectivity)
                        }
                        .padding(.top, 4)
                    }
                    .padding(6)
                }

                GroupBox("最新会话 Token 与缓存速览") {
                    VStack(alignment: .leading, spacing: 8) {
                        if let active = tokenManager.activeConversation {
                            HStack {
                                Text(active.title)
                                    .font(.callout.bold())
                                    .lineLimit(1)
                                Spacer()
                                Button("查看详细明细") {
                                    navState.selectedTab = .tokens
                                }
                                .controlSize(.small)
                            }
                            HStack(spacing: 14) {
                                MiniMetric(label: "总输入", value: TokenUsageManager.formatTokens(active.totalInput))
                                MiniMetric(label: "新增未缓存", value: TokenUsageManager.formatTokens(active.uncachedInput))
                                MiniMetric(label: "命中缓存", value: TokenUsageManager.formatTokens(active.cacheRead), accent: .green)
                                MiniMetric(label: "缓存命中率", value: TokenUsageManager.formatPercent(active.cacheHitRate), accent: .blue)
                                MiniMetric(label: "输出 Token", value: TokenUsageManager.formatTokens(active.output), accent: .purple)
                            }
                        } else {
                            HStack {
                                Text("暂未检测到 Antigravity 对话记录（开始对话后会自动实时刷新）")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("打开统计页") {
                                    navState.selectedTab = .tokens
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(6)
                }

                GroupBox("本地代理端口探测") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("优先识别 Clash / Mihomo / v2ray / Surge 常用本地端口（使用前请在代理软件中关闭 TUN 模式）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(proxyManager.isScanningPorts ? "扫描中..." : "重新扫描") {
                                Task { await proxyManager.scanPorts() }
                            }
                            .disabled(proxyManager.isScanningPorts)
                        }

                        let activePorts = proxyManager.portCandidates.filter { $0.reachable }
                        if activePorts.isEmpty {
                            Text("暂未探测到已开启的常用本地代理端口（请先启动 Clash / Mihomo 等代理软件，或在「代理设置」手动填写端口）。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(activePorts) { item in
                                HStack {
                                    Circle().fill(Color.green).frame(width: 8, height: 8)
                                    Text(":\(item.port)  \(item.label)")
                                        .font(.callout.monospacedDigit())
                                    Spacer()
                                    if let ms = item.latencyMs {
                                        Text("\(ms) ms")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    if proxyManager.config.port == item.port {
                                        Text("当前使用")
                                            .font(.caption.bold())
                                            .foregroundStyle(.green)
                                    } else {
                                        Button("设为默认") {
                                            proxyManager.config.host = "127.0.0.1"
                                            proxyManager.config.port = item.port
                                            proxyManager.config.type = item.suggestedType
                                            proxyManager.saveConfig()
                                        }
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                    }
                    .padding(6)
                }

                if let res = proxyManager.connectivityResult {
                    GroupBox("连通性与出口 IP 检测结果") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("出口 IP: \(res.egressIP)")
                                    .font(.headline.monospaced())
                                if !res.location.isEmpty {
                                    Text("(\(res.location))")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            ForEach(res.endpoints) { ep in
                                HStack {
                                    Image(systemName: ep.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .foregroundStyle(ep.ok ? .green : .red)
                                    Text(ep.name)
                                        .frame(width: 110, alignment: .leading)
                                    Text(ep.detail)
                                        .font(.callout.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                            }
                        }
                        .padding(6)
                    }
                }

                if !proxyManager.statusMessage.isEmpty {
                    Text(proxyManager.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var instanceSummary: String {
        var parts: [String] = []
        if runtimeManager.instanceInfo.proxiedRunning {
            parts.append("代理版运行中 (PID \(runtimeManager.instanceInfo.proxiedPids.map(String.init).joined(separator: ",")))")
        }
        if runtimeManager.instanceInfo.originalRunning {
            parts.append("原版运行中 (PID \(runtimeManager.instanceInfo.originalPids.map(String.init).joined(separator: ",")))")
        }
        return parts.isEmpty ? "未检测到运行中的 Antigravity" : parts.joined(separator: " | ")
    }
}

struct TokenUsageTab: View {
    @ObservedObject var tokenManager: TokenUsageManager
    @State private var selectedRange: TokenTimeRange = .currentConversation
    @State private var selectedConversationId: String = ""

    private var selectedConversation: ConversationUsageSummary? {
        if let hit = tokenManager.conversations.first(where: { $0.id == selectedConversationId }) {
            return hit
        }
        return tokenManager.activeConversation
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Picker("统计范围", selection: $selectedRange) {
                        ForEach(TokenTimeRange.allCases) { r in
                            Text(r.rawValue).tag(r)
                        }
                    }
                    .pickerStyle(.segmented)

                    Spacer()

                    Button {
                        tokenManager.refreshNow()
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                }

                if let err = tokenManager.scanError {
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(.orange)
                }

                let totals = tokenManager.totals(for: selectedRange)
                HStack(spacing: 12) {
                    KpiCard(
                        title: "总输入 Token",
                        value: TokenUsageManager.formatTokens(totals.totalInput),
                        subtitle: "新增未缓存: \(TokenUsageManager.formatExactTokens(totals.uncachedInput))",
                        color: .primary
                    )
                    KpiCard(
                        title: "命中缓存 (Cache Read)",
                        value: TokenUsageManager.formatTokens(totals.cacheRead),
                        subtitle: "精确值: \(TokenUsageManager.formatExactTokens(totals.cacheRead))",
                        color: .green
                    )
                    VStack(alignment: .leading, spacing: 6) {
                        Text("缓存命中率")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(TokenUsageManager.formatPercent(totals.cacheHitRate))
                            .font(.title2.bold().monospacedDigit())
                            .foregroundStyle(.blue)
                        ProgressView(value: min(max(totals.cacheHitRate, 0), 1))
                            .tint(.blue)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    KpiCard(
                        title: "输出 Token (Output)",
                        value: TokenUsageManager.formatTokens(totals.output),
                        subtitle: "共 \(totals.stepCount) 次模型调用",
                        color: .purple
                    )
                }

                let models = tokenManager.modelBreakdown(for: selectedRange)
                if !models.isEmpty {
                    GroupBox("按模型统计（\(selectedRange.rawValue)）") {
                        VStack(spacing: 6) {
                            ForEach(models) { m in
                                HStack {
                                    Text(m.model)
                                        .font(.callout.monospaced())
                                        .frame(width: 190, alignment: .leading)
                                    Text("\(m.stepCount) 步")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 54, alignment: .leading)
                                    Text("新增 \(TokenUsageManager.formatTokens(m.uncachedInput))")
                                        .font(.caption.monospacedDigit())
                                        .frame(width: 90, alignment: .leading)
                                    Text("缓存 \(TokenUsageManager.formatTokens(m.cacheRead)) (\(TokenUsageManager.formatPercent(m.cacheHitRate)))")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.green)
                                        .frame(width: 150, alignment: .leading)
                                    Spacer()
                                    Text("输出 \(TokenUsageManager.formatTokens(m.output))")
                                        .font(.caption.bold().monospacedDigit())
                                        .foregroundStyle(.purple)
                                }
                            }
                        }
                        .padding(6)
                    }
                }

                GroupBox("单会话每一步明细（倒序）") {
                    VStack(alignment: .leading, spacing: 10) {
                        if tokenManager.conversations.isEmpty {
                            Text("暂未发现包含 Token 记录的 Antigravity 会话日志。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else {
                            HStack {
                                Picker("选择会话", selection: Binding(
                                    get: { selectedConversation?.id ?? "" },
                                    set: { selectedConversationId = $0 }
                                )) {
                                    ForEach(tokenManager.conversations) { conv in
                                        Text("\(conv.title)（命中 \(TokenUsageManager.formatPercent(conv.cacheHitRate)) · 输出 \(TokenUsageManager.formatTokens(conv.output))）")
                                            .tag(conv.id)
                                    }
                                }
                                .labelsHidden()
                            }

                            if let conv = selectedConversation {
                                HStack(spacing: 16) {
                                    Text("模型: \(conv.primaryModel)")
                                    Text("调用次数: \(conv.stepCount)")
                                    Text("新增输入: \(TokenUsageManager.formatExactTokens(conv.uncachedInput))")
                                    Text("命中缓存: \(TokenUsageManager.formatExactTokens(conv.cacheRead)) (\(TokenUsageManager.formatPercent(conv.cacheHitRate)))")
                                        .foregroundStyle(.green)
                                    Text("输出: \(TokenUsageManager.formatExactTokens(conv.output))")
                                        .foregroundStyle(.purple)
                                }
                                .font(.caption.monospacedDigit())

                                Divider()

                                HStack {
                                    Text("时间").frame(width: 68, alignment: .leading)
                                    Text("Step").frame(width: 44, alignment: .leading)
                                    Text("模型").frame(width: 160, alignment: .leading)
                                    Text("新增输入").frame(width: 78, alignment: .trailing)
                                    Text("命中缓存").frame(width: 82, alignment: .trailing)
                                    Text("命中率").frame(width: 58, alignment: .trailing)
                                    Text("输出").frame(width: 68, alignment: .trailing)
                                }
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)

                                ForEach(Array(conv.steps.reversed())) { step in
                                    HStack {
                                        Text(formatTime(step.createdAt, raw: step.createdAtRaw))
                                            .frame(width: 68, alignment: .leading)
                                        Text("#\(step.stepIndex)")
                                            .frame(width: 44, alignment: .leading)
                                        Text(step.model)
                                            .lineLimit(1)
                                            .frame(width: 160, alignment: .leading)
                                        Text(TokenUsageManager.formatExactTokens(step.uncachedInput))
                                            .frame(width: 78, alignment: .trailing)
                                        Text(TokenUsageManager.formatExactTokens(step.cacheRead))
                                            .foregroundStyle(.green)
                                            .frame(width: 82, alignment: .trailing)
                                        Text(TokenUsageManager.formatPercent(step.cacheHitRate))
                                            .foregroundStyle(.blue)
                                            .frame(width: 58, alignment: .trailing)
                                        Text(TokenUsageManager.formatExactTokens(step.output))
                                            .foregroundStyle(.purple)
                                            .frame(width: 68, alignment: .trailing)
                                    }
                                    .font(.caption.monospacedDigit())
                                }
                            }
                        }
                    }
                    .padding(6)
                }
            }
        }
        .onAppear {
            if selectedConversationId.isEmpty, let first = tokenManager.activeConversation {
                selectedConversationId = first.id
            }
        }
    }

    private func formatTime(_ date: Date?, raw: String) -> String {
        if let d = date {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            return f.string(from: d)
        }
        return String(raw.suffix(9).prefix(8))
    }
}

private struct KpiCard: View {
    let title: String
    let value: String
    let subtitle: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title2.bold().monospacedDigit())
                .foregroundStyle(color)
            Text(subtitle)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct MiniMetric: View {
    let label: String
    let value: String
    var accent: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.bold().monospacedDigit())
                .foregroundStyle(accent)
        }
    }
}

struct SettingsTab: View {
    @ObservedObject var proxyManager: ProxyManager
    @State private var bypassText: String = ""

    var body: some View {
        Form {
            Section("基础代理配置") {
                Toggle("启用透明代理注入", isOn: $proxyManager.config.enabled)
                Picker("代理协议", selection: $proxyManager.config.type) {
                    ForEach(ProxyType.allCases) { t in
                        Text(t.displayName).tag(t)
                    }
                }
                TextField("代理地址 (Host)", text: $proxyManager.config.host)
                TextField("代理端口 (Port)", value: $proxyManager.config.port, format: .number)
            }

            Section("可选认证（需要账号密码的上游代理）") {
                TextField("用户名（可选）", text: $proxyManager.config.username)
                SecureField("密码（可选）", text: $proxyManager.config.password)
            }

            Section("FakeIP 与高级选项") {
                Toggle("启用跨进程 FakeIP (198.18.0.0/15，解决 Go 子进程直连 DNS 绕过)", isOn: $proxyManager.config.fakeIpEnabled)
                TextField("握手超时 (ms)", value: $proxyManager.config.timeoutMs, format: .number)
                VStack(alignment: .leading, spacing: 4) {
                    Text("绕过直连域名（逗号分隔，内网 IP 段默认自动直连以兼容校内 VPN）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("localhost, 127.0.0.1, local, internal", text: $bypassText)
                }
            }

            HStack {
                Spacer()
                Button("恢复默认 (127.0.0.1:7890 SOCKS5)") {
                    proxyManager.config = .default
                    bypassText = proxyManager.config.bypassDomains.joined(separator: ", ")
                    proxyManager.saveConfig()
                }
                Button("保存配置") {
                    proxyManager.config.bypassDomains = bypassText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    proxyManager.saveConfig()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            bypassText = proxyManager.config.bypassDomains.joined(separator: ", ")
        }
    }
}

struct LogsTab: View {
    @ObservedObject var proxyManager: ProxyManager
    @State private var filterText = ""
    @State private var onlyErrors = false

    private var filteredLogs: [ProxyLogEntry] {
        proxyManager.logs.reversed().filter { item in
            if onlyErrors && item.ok { return false }
            if filterText.isEmpty { return true }
            return item.target.localizedCaseInsensitiveContains(filterText)
                || item.proc.localizedCaseInsensitiveContains(filterText)
                || (item.err ?? "").localizedCaseInsensitiveContains(filterText)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("过滤目标域名 / 进程名...", text: $filterText)
                    .textFieldStyle(.roundedBorder)
                Toggle("仅显示错误", isOn: $onlyErrors)
                Button("清空日志") {
                    proxyManager.clearLogs()
                }
            }

            List(filteredLogs) { entry in
                HStack(spacing: 8) {
                    Image(systemName: entry.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(entry.ok ? .green : .red)
                    Text(entry.ts.suffix(8))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(entry.proc)
                        .font(.caption.monospaced())
                        .frame(width: 110, alignment: .leading)
                        .lineLimit(1)
                    Text(entry.proto)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15))
                        .clipShape(Capsule())
                    Text(entry.target)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                    Spacer()
                    if let err = entry.err, !err.isEmpty {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    } else {
                        Text("\(entry.ms) ms")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        }
    }
}

struct PatchGuardTab: View {
    @ObservedObject var runtimeManager: RuntimeManager

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("版本一致性与 Patch Guard") {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledRow(label: "原版路径", value: AppPaths.sourceAppURL.path)
                    LabeledRow(label: "原版版本", value: runtimeManager.sourceVersionText)
                    LabeledRow(label: "Runtime 副本", value: AppPaths.runtimeAppURL.path)
                    LabeledRow(label: "副本版本", value: runtimeManager.runtimeVersionText)
                    LabeledRow(label: "同步状态", value: runtimeManager.syncState.summaryText)

                    HStack(spacing: 10) {
                        Button("立即克隆并重签 Runtime") {
                            Task { await runtimeManager.syncRuntime() }
                        }
                        .buttonStyle(.borderedProminent)

                        Button("刷新检测") {
                            runtimeManager.refreshState()
                        }

                        Button("在 Finder 中显示 Runtime") {
                            NSWorkspace.shared.activateFileViewerSelecting([AppPaths.runtimeDir])
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(6)
            }

            GroupBox("同步与重签日志") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if runtimeManager.lastSyncLog.isEmpty {
                            Text("点击「立即克隆并重签 Runtime」后，此处将显示 APFS 复制、注入与 inside-out 重签明细。")
                                .foregroundStyle(.secondary)
                                .font(.callout)
                        } else {
                            ForEach(runtimeManager.lastSyncLog, id: \.self) { line in
                                Text(line)
                                    .font(.caption.monospaced())
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(6)
                }
            }
        }
    }
}

private struct LabeledRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .textSelection(.enabled)
            Spacer()
        }
        .font(.callout)
    }
}

private struct StatusPill: View {
    let title: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title).font(.caption.bold())
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(color.opacity(0.14))
        .clipShape(Capsule())
    }
}
