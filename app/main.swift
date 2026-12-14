import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var dashboardWindow: NSWindow?
    private var proxyStatusMenuItem: NSMenuItem?
    private var activeTokenMenuItem: NSMenuItem?
    private var todayTokenMenuItem: NSMenuItem?

    private let proxyManager = ProxyManager()
    private let runtimeManager = RuntimeManager()
    private let tokenManager = TokenUsageManager()
    private let navState = NavigationState()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMenuBar()
        openDashboard()
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "network.badge.shield.half.filled", accessibilityDescription: "Antigravity Proxy")
                ?? NSImage(systemSymbolName: "network", accessibilityDescription: "Antigravity Proxy")
            button.title = " AGP"
        }

        let menu = NSMenu()
        menu.delegate = self

        let proxyLine = NSMenuItem(title: "代理: 正在加载...", action: nil, keyEquivalent: "")
        proxyLine.isEnabled = false
        menu.addItem(proxyLine)
        proxyStatusMenuItem = proxyLine

        let activeLine = NSMenuItem(title: "活跃会话: 正在扫描...", action: nil, keyEquivalent: "")
        activeLine.isEnabled = false
        menu.addItem(activeLine)
        activeTokenMenuItem = activeLine

        let todayLine = NSMenuItem(title: "今日累计: 正在扫描...", action: nil, keyEquivalent: "")
        todayLine.isEnabled = false
        menu.addItem(todayLine)
        todayTokenMenuItem = todayLine

        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "打开控制面板", action: #selector(openDashboard), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let tokenItem = NSMenuItem(title: "查看 Token 与缓存统计", action: #selector(openTokenUsage), keyEquivalent: "k")
        tokenItem.target = self
        menu.addItem(tokenItem)

        let launchItem = NSMenuItem(title: "一键启动代理版 Antigravity", action: #selector(launchProxied), keyEquivalent: "l")
        launchItem.target = self
        menu.addItem(launchItem)

        let checkItem = NSMenuItem(title: "检测出口 IP 与连通性", action: #selector(checkConnectivity), keyEquivalent: "t")
        checkItem.target = self
        menu.addItem(checkItem)

        let syncItem = NSMenuItem(title: "立即同步 / 重签 Runtime", action: #selector(syncRuntime), keyEquivalent: "r")
        syncItem.target = self
        menu.addItem(syncItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 Antigravity Proxy", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
    }

    func menuWillOpen(_ menu: NSMenu) {
        tokenManager.refreshNow()
        proxyStatusMenuItem?.title = "代理: \(proxyManager.config.type.displayName) \(proxyManager.config.host):\(proxyManager.config.port) (\(proxyManager.config.enabled ? "启用" : "暂停"))"
        if let active = tokenManager.activeConversation {
            activeTokenMenuItem?.title = "活跃会话: 输入 \(TokenUsageManager.formatTokens(active.totalInput)) · 缓存命中 \(TokenUsageManager.formatPercent(active.cacheHitRate)) · 输出 \(TokenUsageManager.formatTokens(active.output))"
        } else {
            activeTokenMenuItem?.title = "活跃会话: 暂无 Token 记录"
        }
        let today = tokenManager.totals(for: .today)
        todayTokenMenuItem?.title = "今日累计: 缓存命中 \(TokenUsageManager.formatPercent(today.cacheHitRate)) (\(TokenUsageManager.formatTokens(today.cacheRead))) · 输出 \(TokenUsageManager.formatTokens(today.output))"
    }

    @objc func openDashboard() {
        if dashboardWindow == nil {
            let rootView = DashboardView(
                proxyManager: proxyManager,
                runtimeManager: runtimeManager,
                tokenManager: tokenManager,
                navState: navState
            )
            let hosting = NSHostingController(rootView: rootView)
            let win = NSWindow(contentViewController: hosting)
            win.title = "Antigravity Proxy"
            win.setContentSize(NSSize(width: 820, height: 580))
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            win.isReleasedWhenClosed = false
            win.center()
            dashboardWindow = win
        }
        NSApp.activate(ignoringOtherApps: true)
        dashboardWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func openTokenUsage() {
        navState.selectedTab = .tokens
        tokenManager.refreshNow()
        openDashboard()
    }

    @objc private func launchProxied() {
        Task {
            let (ok, msg) = await runtimeManager.launchProxiedAntigravity(config: proxyManager.config)
            if !ok {
                openDashboard()
                let alert = NSAlert()
                alert.messageText = "无法启动代理版 Antigravity"
                alert.informativeText = msg
                alert.runModal()
            } else {
                proxyManager.statusMessage = msg
            }
        }
    }

    @objc private func checkConnectivity() {
        navState.selectedTab = .overview
        openDashboard()
        Task { await proxyManager.checkConnectivity() }
    }

    @objc private func syncRuntime() {
        navState.selectedTab = .patchGuard
        openDashboard()
        Task { _ = await runtimeManager.syncRuntime() }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

@main
struct AntigravityProxyMain {
    @MainActor
    static func main() async {
        let args = CommandLine.arguments
        if args.contains("--help") || args.contains("-h") {
            print("""
            AntigravityProxy - macOS 免 TUN 透明代理与 Token 缓存监控工具
            用法:
              AntigravityProxy                      启动菜单栏应用与控制面板
              AntigravityProxy --sync-only          无头模式同步并重签 Runtime Antigravity.app
              AntigravityProxy --check-connectivity 测试当前配置代理的出口 IP 与 Google 连通性
              AntigravityProxy --token-stats        汇总本地所有 Antigravity 会话的 Token 与缓存统计
              AntigravityProxy --token-stats-file <path>  解析指定 transcript.jsonl 的 Token 与缓存统计
            """)
            return
        }

        if let idx = args.firstIndex(of: "--token-stats-file"), idx + 1 < args.count {
            let path = args[idx + 1]
            let url = URL(fileURLWithPath: path)
            guard let summary = TokenUsageManager.parseTranscriptFile(url: url, conversationId: url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent) else {
                fputs("ERROR: 无法解析文件 \(path)\n", stderr)
                Foundation.exit(1)
            }
            print("TITLE: \(summary.title)")
            print("STEPS: \(summary.stepCount)")
            print("UNCACHED_INPUT: \(summary.uncachedInput)")
            print("CACHE_READ: \(summary.cacheRead)")
            print("TOTAL_INPUT: \(summary.totalInput)")
            print("CACHE_HIT_RATE: \(TokenUsageManager.formatPercent(summary.cacheHitRate))")
            print("OUTPUT: \(summary.output)")
            for step in summary.steps.prefix(3) {
                print("  step=\(step.stepIndex) model=\(step.model) input=\(step.uncachedInput) cache_read=\(step.cacheRead) output=\(step.output)")
            }
            Foundation.exit(0)
        }

        if args.contains("--token-stats") {
            let (convs, _, err) = TokenUsageManager.scanBrainDirectory(cache: [:])
            if let err {
                fputs("ERROR: \(err)\n", stderr)
                Foundation.exit(1)
            }
            let totals = TokenUsageManager.aggregate(steps: convs.flatMap(\.steps))
            print("CONVERSATIONS: \(convs.count)")
            print("STEPS: \(totals.stepCount)")
            print("UNCACHED_INPUT: \(totals.uncachedInput)")
            print("CACHE_READ: \(totals.cacheRead)")
            print("CACHE_HIT_RATE: \(TokenUsageManager.formatPercent(totals.cacheHitRate))")
            print("OUTPUT: \(totals.output)")
            Foundation.exit(0)
        }

        if args.contains("--check-connectivity") {
            let pm = ProxyManager(startMonitoring: false)
            print("CONFIG: \(pm.config.type.rawValue) \(pm.config.host):\(pm.config.port) enabled=\(pm.config.enabled)")
            await pm.checkConnectivity()
            guard let res = pm.connectivityResult else {
                fputs("ERROR: connectivity check produced no result\n", stderr)
                Foundation.exit(1)
            }
            print("EGRESS_IP: \(res.egressIP)\(res.location.isEmpty ? "" : " (\(res.location))")")
            var allOk = true
            for ep in res.endpoints {
                print("ENDPOINT: \(ep.name) ok=\(ep.ok) code=\(ep.httpCode) ms=\(ep.latencyMs) detail=\(ep.detail)")
                if !ep.ok { allOk = false }
            }
            Foundation.exit(allOk ? 0 : 1)
        }

        if args.contains("--sync-only") {
            let rm = RuntimeManager(startMonitoring: false)
            let ok = await rm.syncRuntime()
            for line in rm.lastSyncLog {
                print(line)
            }
            if !ok {
                fputs("ERROR: \(rm.syncState.summaryText)\n", stderr)
                Foundation.exit(1)
            }
            print("SYNC OK: \(rm.syncState.summaryText)")
            Foundation.exit(0)
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
