import Foundation

enum ProxyType: String, Codable, CaseIterable, Identifiable, Sendable {
    case socks5
    case http

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .socks5: return "SOCKS5"
        case .http: return "HTTP / HTTPS"
        }
    }
}

struct ProxyConfig: Codable, Equatable, Sendable {
    var enabled: Bool = true
    var type: ProxyType = .socks5
    var host: String = "127.0.0.1"
    var port: Int = 7890
    var username: String = ""
    var password: String = ""
    var fakeIpEnabled: Bool = true
    var timeoutMs: Int = 8000
    var bypassDomains: [String] = ["localhost", "127.0.0.1", "local", "internal"]
    var autoWatchUpdates: Bool = true

    static let `default` = ProxyConfig()
}

struct ProxyLogEntry: Codable, Identifiable, Sendable {
    let id = UUID()
    let ts: String
    let pid: Int
    let proc: String
    let proto: String
    let action: String
    let target: String
    let ms: Int
    let ok: Bool
    let err: String?

    enum CodingKeys: String, CodingKey {
        case ts, pid, proc, proto, action, target, ms, ok, err
    }
}

struct PortCandidate: Identifiable, Hashable, Sendable {
    let id = UUID()
    let port: Int
    let label: String
    let suggestedType: ProxyType
    var reachable: Bool
    var latencyMs: Int?
}

struct ConnectivityEndpointStatus: Identifiable, Sendable {
    let id = UUID()
    let name: String
    let url: String
    let ok: Bool
    let httpCode: Int
    let latencyMs: Int
    let detail: String
}

struct ConnectivityResult: Sendable {
    let checkedAt: Date
    let egressIP: String
    let location: String
    let endpoints: [ConnectivityEndpointStatus]
}

struct VersionStamp: Codable, Equatable, Sendable {
    let shortVersion: String
    let buildVersion: String
    let languageServerMtime: Double
    let syncedAt: Date
    let dylibSha256: String
}

enum RuntimeSyncState: Equatable, Sendable {
    case unknown
    case missingSource
    case needsInitialSync
    case updateAvailable(sourceVersion: String, runtimeVersion: String)
    case syncing(String)
    case synced(VersionStamp)
    case failed(String)

    var summaryText: String {
        switch self {
        case .unknown:
            return "正在检查 Runtime 状态..."
        case .missingSource:
            return "未在 /Applications/Antigravity.app 找到原版应用"
        case .needsInitialSync:
            return "尚未生成代理版 Runtime（点击同步即可）"
        case .updateAvailable(let src, let rt):
            return "检测到原版已更新（原版 \(src) / 当前副本 \(rt)），建议同步"
        case .syncing(let step):
            return "同步中: \(step)"
        case .synced(let stamp):
            return "已就绪 · Antigravity \(stamp.shortVersion) (\(stamp.buildVersion))"
        case .failed(let msg):
            return "同步失败: \(msg)"
        }
    }

    var isReady: Bool {
        if case .synced = self { return true }
        return false
    }
}

struct RunningInstanceInfo: Equatable, Sendable {
    var originalRunning: Bool = false
    var proxiedRunning: Bool = false
    var originalPids: [Int] = []
    var proxiedPids: [Int] = []
}
