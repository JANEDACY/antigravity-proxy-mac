import Foundation
import Darwin

enum AppPaths {
    static var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("AntigravityProxy", isDirectory: true)
    }

    static var configURL: URL {
        supportDir.appendingPathComponent("config.json")
    }

    static var logURL: URL {
        supportDir.appendingPathComponent("proxy.log")
    }

    static var fakeIPURL: URL {
        supportDir.appendingPathComponent("fakeip.shm")
    }

    static var runtimeDir: URL {
        supportDir.appendingPathComponent("Runtime", isDirectory: true)
    }

    static var runtimeAppURL: URL {
        runtimeDir.appendingPathComponent("Antigravity.app", isDirectory: true)
    }

    static var versionStampURL: URL {
        runtimeDir.appendingPathComponent("version.stamp")
    }

    static var sourceAppURL: URL {
        URL(fileURLWithPath: "/Applications/Antigravity.app", isDirectory: true)
    }
}

@MainActor
final class ProxyManager: ObservableObject {
    @Published var config: ProxyConfig = .default
    @Published var portCandidates: [PortCandidate] = []
    @Published var isScanningPorts = false
    @Published var isCheckingConnectivity = false
    @Published var connectivityResult: ConnectivityResult?
    @Published var logs: [ProxyLogEntry] = []
    @Published var statusMessage: String = ""

    private var logOffset: UInt64 = 0
    private var logTimer: Timer?
    private let maxLogEntries = 500

    nonisolated static let knownPorts: [(Int, String, ProxyType)] = [
        (12002, "iKuuuVPN SOCKS5 端口", .socks5),
        (7890, "Clash / Mihomo 混合端口", .socks5),
        (7897, "Clash Verge Rev 默认端口", .socks5),
        (7891, "Clash SOCKS5 端口", .socks5),
        (7892, "Clash / Mihomo 备用端口", .socks5),
        (7893, "Mihomo Party 备用端口", .socks5),
        (10808, "v2ray / Xray SOCKS5", .socks5),
        (10809, "v2ray / Xray HTTP", .http),
        (2080, "sing-box / Nekoray", .socks5),
        (6152, "Surge HTTP", .http),
        (6153, "Surge SOCKS5", .socks5)
    ]

    init(startMonitoring: Bool = true) {
        try? FileManager.default.createDirectory(at: AppPaths.supportDir, withIntermediateDirectories: true)
        let configExists = FileManager.default.fileExists(atPath: AppPaths.configURL.path)
        loadConfig()
        if startMonitoring {
            if !configExists {
                Task {
                    await autoDetectInitialPort()
                }
            } else {
                Task {
                    await scanPorts()
                }
            }
            startLogTail()
        }
    }

    func loadConfig() {
        guard let data = try? Data(contentsOf: AppPaths.configURL),
              let decoded = try? JSONDecoder().decode(ProxyConfig.self, from: data) else {
            saveConfig()
            return
        }
        config = decoded
    }

    func saveConfig() {
        try? FileManager.default.createDirectory(at: AppPaths.supportDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(config) {
            try? data.write(to: AppPaths.configURL, options: .atomic)
            statusMessage = "配置已保存（运行中的代理进程将在 1 秒内热加载）"
        }
    }

    func autoDetectInitialPort() async {
        await scanPorts()
        if let first = portCandidates.first(where: { $0.reachable }) {
            config.host = "127.0.0.1"
            config.port = first.port
            config.type = first.suggestedType
            saveConfig()
            statusMessage = "已自动检测到可用本地代理: \(first.label) (:\(first.port))"
        }
    }

    func scanPorts() async {
        isScanningPorts = true
        let host = config.host.isEmpty ? "127.0.0.1" : config.host
        let results = await Task.detached(priority: .userInitiated) {
            Self.probeKnownPorts(host: host)
        }.value
        portCandidates = results
        isScanningPorts = false
    }

    nonisolated private static func probeKnownPorts(host: String) -> [PortCandidate] {
        Self.knownPorts.map { (port, label, ptype) in
            let (ok, ms) = Self.tcpProbe(host: host, port: port, timeoutMs: 250)
            return PortCandidate(
                port: port,
                label: label,
                suggestedType: ptype,
                reachable: ok,
                latencyMs: ok ? ms : nil
            )
        }
    }

    nonisolated static func tcpProbe(host: String, port: Int, timeoutMs: Int) -> (Bool, Int) {
        let start = DispatchTime.now().uptimeNanoseconds
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return (false, 0) }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = in_port_t(UInt16(port).bigEndian)
        let targetHost = (host == "localhost") ? "127.0.0.1" : host
        guard inet_pton(AF_INET, targetHost, &sin.sin_addr) == 1 else {
            return (false, 0)
        }

        let rc = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if rc == 0 {
            let ms = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            return (true, max(ms, 1))
        }
        if errno != EINPROGRESS {
            return (false, 0)
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let prc = poll(&pfd, 1, Int32(timeoutMs))
        guard prc > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
            return (false, 0)
        }

        var soErr: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
        guard soErr == 0 else { return (false, 0) }

        let ms = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        return (true, max(ms, 1))
    }

    func checkConnectivity() async {
        isCheckingConnectivity = true
        let cfg = config
        let result = await Task.detached(priority: .userInitiated) {
            Self.runConnectivityChecks(config: cfg)
        }.value
        connectivityResult = result
        isCheckingConnectivity = false
    }

    nonisolated private static func runConnectivityChecks(config: ProxyConfig) -> ConnectivityResult {
        let proxyArgs: [String] = {
            var args: [String] = []
            if config.enabled {
                if config.type == .socks5 {
                    args += ["--socks5-hostname", "\(config.host):\(config.port)"]
                } else {
                    args += ["--proxy", "http://\(config.host):\(config.port)"]
                }
                if !config.username.isEmpty {
                    args += ["--proxy-user", "\(config.username):\(config.password)"]
                }
            }
            return args
        }()

        var egressIP = "未知"
        var location = ""
        let traceRes = curlCheck(url: "https://www.cloudflare.com/cdn-cgi/trace", extraArgs: proxyArgs, bodyCapture: true)
        var ipCode = traceRes.code
        var ipMs = traceRes.ms
        var ipDetail = traceRes.detail

        if traceRes.code == 200 {
            for line in traceRes.body.split(separator: "\n") {
                if line.hasPrefix("ip=") {
                    egressIP = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                } else if line.hasPrefix("loc=") {
                    location = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        if egressIP == "未知" {
            let ipify = curlCheck(url: "https://api.ipify.org?format=json", extraArgs: proxyArgs, bodyCapture: true)
            ipCode = ipify.code
            ipMs = ipify.ms
            ipDetail = ipify.detail
            if ipify.code == 200, let bodyData = ipify.body.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
               let ip = json["ip"] as? String {
                egressIP = ip
            }
        }

        if location.isEmpty {
            let ipinfo = curlCheck(url: "https://ipinfo.io/json", extraArgs: proxyArgs, bodyCapture: true)
            if ipinfo.code == 200, let bodyData = ipinfo.body.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                if egressIP == "未知", let ip = json["ip"] as? String {
                    egressIP = ip
                    ipCode = ipinfo.code
                    ipMs = ipinfo.ms
                }
                let city = json["city"] as? String ?? ""
                let country = json["country"] as? String ?? ""
                let org = json["org"] as? String ?? ""
                location = [country, city, org].filter { !$0.isEmpty }.joined(separator: " · ")
            }
        }

        let ipStatus = ConnectivityEndpointStatus(
            name: "出口 IP 检测",
            url: "https://www.cloudflare.com/cdn-cgi/trace",
            ok: egressIP != "未知",
            httpCode: ipCode,
            latencyMs: ipMs,
            detail: egressIP != "未知" ? "\(egressIP)\(location.isEmpty ? "" : " · \(location)")" : ipDetail
        )

        let oauth = curlCheck(url: "https://oauth2.googleapis.com", extraArgs: proxyArgs, bodyCapture: false)
        let oauthStatus = ConnectivityEndpointStatus(
            name: "Google OAuth",
            url: "https://oauth2.googleapis.com",
            ok: oauth.code > 0 && oauth.code < 500,
            httpCode: oauth.code,
            latencyMs: oauth.ms,
            detail: oauth.detail
        )

        let gemini = curlCheck(url: "https://generativelanguage.googleapis.com", extraArgs: proxyArgs, bodyCapture: false)
        let geminiStatus = ConnectivityEndpointStatus(
            name: "Gemini API",
            url: "https://generativelanguage.googleapis.com",
            ok: gemini.code > 0 && gemini.code < 500,
            httpCode: gemini.code,
            latencyMs: gemini.ms,
            detail: gemini.detail
        )

        return ConnectivityResult(
            checkedAt: Date(),
            egressIP: egressIP,
            location: location,
            endpoints: [ipStatus, oauthStatus, geminiStatus]
        )
    }

    nonisolated private static func curlCheck(url: String, extraArgs: [String], bodyCapture: Bool) -> (ok: Bool, code: Int, ms: Int, body: String, detail: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        var args = [
            "-sS",
            "--max-time", "8",
            "--connect-timeout", "5",
            "-o", bodyCapture ? "-" : "/dev/null",
            "-w", "\n%{http_code} %{time_total}"
        ]
        args += extraArgs
        args.append(url)
        proc.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return (false, 0, 0, "", error.localizedDescription)
        }

        let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let lines = outStr.split(separator: "\n", omittingEmptySubsequences: false)
        let metaLine = lines.last.map(String.init) ?? ""
        let parts = metaLine.split(separator: " ")
        let code = parts.first.flatMap { Int($0) } ?? 0
        let sec = (parts.count > 1 ? Double(parts[1]) : nil) ?? 0
        let ms = Int(sec * 1000)
        let body = lines.dropLast().joined(separator: "\n")

        if proc.terminationStatus != 0 || code == 0 {
            return (false, code, ms, body, errStr.isEmpty ? "连接超时或失败" : errStr)
        }
        return (code >= 200 && code < 500, code, ms, body, "HTTP \(code) · \(ms) ms")
    }

    func startLogTail() {
        readNewLogBytes(reset: true)
        logTimer?.invalidate()
        logTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.readNewLogBytes(reset: false)
            }
        }
    }

    func readNewLogBytes(reset: Bool) {
        let url = AppPaths.logURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            if reset {
                logs.removeAll()
                logOffset = 0
            }
            return
        }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? UInt64 else { return }

        if reset || fileSize < logOffset {
            logOffset = fileSize > 65536 ? fileSize - 65536 : 0
            if reset { logs.removeAll() }
        }
        guard fileSize > logOffset else { return }

        guard let fh = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? fh.close() }
        try? fh.seek(toOffset: logOffset)
        let data = fh.readDataToEndOfFile()
        logOffset += UInt64(data.count)

        guard let text = String(data: data, encoding: .utf8) else { return }
        let decoder = JSONDecoder()
        var parsed: [ProxyLogEntry] = []
        for line in text.split(separator: "\n") {
            if let lineData = line.data(using: .utf8),
               let entry = try? decoder.decode(ProxyLogEntry.self, from: lineData) {
                parsed.append(entry)
            }
        }
        if !parsed.isEmpty {
            logs.append(contentsOf: parsed)
            if logs.count > maxLogEntries {
                logs.removeFirst(logs.count - maxLogEntries)
            }
        }
    }

    func clearLogs() {
        try? Data().write(to: AppPaths.logURL, options: .atomic)
        logs.removeAll()
        logOffset = 0
    }
}
