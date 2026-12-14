import Foundation

enum TokenTimeRange: String, CaseIterable, Identifiable, Sendable {
    case currentConversation = "当前活跃会话"
    case today = "今日"
    case last7Days = "近 7 天"
    case allTime = "全部历史"

    var id: String { rawValue }
}

struct TokenStepUsage: Identifiable, Sendable {
    let id: String
    let conversationId: String
    let stepIndex: Int
    let createdAt: Date?
    let createdAtRaw: String
    let model: String
    let uncachedInput: Int
    let cacheRead: Int
    let output: Int

    var totalInput: Int { uncachedInput + cacheRead }
    var cacheHitRate: Double {
        totalInput > 0 ? Double(cacheRead) / Double(totalInput) : 0.0
    }
}

struct ConversationUsageSummary: Identifiable, Sendable {
    let id: String
    let title: String
    let lastUpdated: Date
    let primaryModel: String
    let stepCount: Int
    let uncachedInput: Int
    let cacheRead: Int
    let output: Int
    let steps: [TokenStepUsage]

    var totalInput: Int { uncachedInput + cacheRead }
    var cacheHitRate: Double {
        totalInput > 0 ? Double(cacheRead) / Double(totalInput) : 0.0
    }
}

struct ModelUsageSummary: Identifiable, Sendable {
    let id: String
    let model: String
    let stepCount: Int
    let uncachedInput: Int
    let cacheRead: Int
    let output: Int

    var totalInput: Int { uncachedInput + cacheRead }
    var cacheHitRate: Double {
        totalInput > 0 ? Double(cacheRead) / Double(totalInput) : 0.0
    }
}

struct UsageTotals: Sendable {
    let stepCount: Int
    let uncachedInput: Int
    let cacheRead: Int
    let output: Int

    var totalInput: Int { uncachedInput + cacheRead }
    var cacheHitRate: Double {
        totalInput > 0 ? Double(cacheRead) / Double(totalInput) : 0.0
    }

    static let zero = UsageTotals(stepCount: 0, uncachedInput: 0, cacheRead: 0, output: 0)
}

struct CachedTranscriptRecord: Sendable {
    let fileSize: UInt64
    let mtime: Double
    let summary: ConversationUsageSummary
}

@MainActor
final class TokenUsageManager: ObservableObject {
    @Published var conversations: [ConversationUsageSummary] = []
    @Published var lastRefreshedAt: Date?
    @Published var scanError: String?

    private var fileCache: [String: CachedTranscriptRecord] = [:]
    private var refreshTimer: Timer?

    nonisolated static var brainDir: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)
    }

    init(startMonitoring: Bool = true) {
        if startMonitoring {
            refreshNow()
            refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshNow()
                }
            }
        }
    }

    var activeConversation: ConversationUsageSummary? {
        conversations.first
    }

    func refreshNow() {
        let existingCache = fileCache
        Task.detached(priority: .utility) {
            let (summaries, updatedCache, err) = Self.scanBrainDirectory(cache: existingCache)
            await MainActor.run {
                self.fileCache = updatedCache
                self.conversations = summaries
                self.scanError = err
                self.lastRefreshedAt = Date()
            }
        }
    }

    func totals(for range: TokenTimeRange) -> UsageTotals {
        let steps = filteredSteps(for: range)
        return Self.aggregate(steps: steps)
    }

    func modelBreakdown(for range: TokenTimeRange) -> [ModelUsageSummary] {
        let steps = filteredSteps(for: range)
        var map: [String: (steps: Int, uncached: Int, cache: Int, out: Int)] = [:]
        for s in steps {
            let key = s.model.isEmpty ? "unknown" : s.model
            var cur = map[key] ?? (0, 0, 0, 0)
            cur.steps += 1
            cur.uncached += s.uncachedInput
            cur.cache += s.cacheRead
            cur.out += s.output
            map[key] = cur
        }
        return map.map { (model, v) in
            ModelUsageSummary(
                id: model,
                model: model,
                stepCount: v.steps,
                uncachedInput: v.uncached,
                cacheRead: v.cache,
                output: v.out
            )
        }.sorted { $0.totalInput > $1.totalInput }
    }

    private func filteredSteps(for range: TokenTimeRange) -> [TokenStepUsage] {
        switch range {
        case .currentConversation:
            return activeConversation?.steps ?? []
        case .today:
            let startOfDay = Calendar.current.startOfDay(for: Date())
            return conversations.flatMap(\.steps).filter { step in
                guard let d = step.createdAt else { return false }
                return d >= startOfDay
            }
        case .last7Days:
            let cutoff = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date.distantPast
            return conversations.flatMap(\.steps).filter { step in
                guard let d = step.createdAt else { return false }
                return d >= cutoff
            }
        case .allTime:
            return conversations.flatMap(\.steps)
        }
    }

    nonisolated static func aggregate(steps: [TokenStepUsage]) -> UsageTotals {
        var uncached = 0
        var cache = 0
        var out = 0
        for s in steps {
            uncached += s.uncachedInput
            cache += s.cacheRead
            out += s.output
        }
        return UsageTotals(stepCount: steps.count, uncachedInput: uncached, cacheRead: cache, output: out)
    }

    nonisolated static func scanBrainDirectory(cache: [String: CachedTranscriptRecord]) -> ([ConversationUsageSummary], [String: CachedTranscriptRecord], String?) {
        let fm = FileManager.default
        let root = Self.brainDir
        guard fm.fileExists(atPath: root.path) else {
            return ([], [:], "未找到 Antigravity 日志目录: \(root.path)")
        }

        let subdirs: [URL]
        do {
            subdirs = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        } catch {
            return ([], cache, "读取日志目录失败: \(error.localizedDescription)")
        }

        var nextCache: [String: CachedTranscriptRecord] = [:]
        var results: [ConversationUsageSummary] = []

        for dir in subdirs {
            let convId = dir.lastPathComponent
            let transcriptURL = dir
                .appendingPathComponent(".system_generated", isDirectory: true)
                .appendingPathComponent("logs", isDirectory: true)
                .appendingPathComponent("transcript.jsonl", isDirectory: false)

            guard let attrs = try? fm.attributesOfItem(atPath: transcriptURL.path),
                  let fileSize = attrs[.size] as? UInt64 else {
                continue
            }
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let key = transcriptURL.path

            if let cached = cache[key],
               cached.fileSize == fileSize,
               abs(cached.mtime - mtime) < 0.001 {
                nextCache[key] = cached
                if cached.summary.stepCount > 0 {
                    results.append(cached.summary)
                }
                continue
            }

            if let parsed = parseTranscriptFile(url: transcriptURL, conversationId: convId, fallbackDate: Date(timeIntervalSince1970: mtime)) {
                nextCache[key] = CachedTranscriptRecord(fileSize: fileSize, mtime: mtime, summary: parsed)
                if parsed.stepCount > 0 {
                    results.append(parsed)
                }
            }
        }

        results.sort { $0.lastUpdated > $1.lastUpdated }
        return (results, nextCache, nil)
    }

    nonisolated static func parseTranscriptFile(url: URL, conversationId: String, fallbackDate: Date = Date()) -> ConversationUsageSummary? {
        guard let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .utf8) else {
            return nil
        }

        var title = ""
        var steps: [TokenStepUsage] = []
        var latestDate: Date?
        var modelCounts: [String: Int] = [:]

        for rawLine in content.split(separator: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let lineData = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }

            let source = obj["source"] as? String ?? ""
            let type = obj["type"] as? String ?? ""

            if title.isEmpty && source == "USER_EXPLICIT" && type == "USER_INPUT" {
                if let rawContent = obj["content"] as? String {
                    let firstLine = rawContent
                        .split(separator: "\n")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty && !($0.hasPrefix("<") && $0.hasSuffix(">")) } ?? ""
                    if !firstLine.isEmpty {
                        title = firstLine.count > 42 ? String(firstLine.prefix(42)) + "…" : firstLine
                    }
                }
            }

            let hasUsage = obj["input_tokens"] != nil || obj["cache_read_tokens"] != nil || obj["output_tokens"] != nil
            guard hasUsage else { continue }

            let uncached = intValue(obj["input_tokens"])
            let cacheRead = intValue(obj["cache_read_tokens"])
            let output = intValue(obj["output_tokens"])
            let stepIndex = intValue(obj["step_index"])
            let model = obj["model"] as? String ?? ""
            let createdRaw = obj["created_at"] as? String ?? ""
            let createdAt = parseISO8601(createdRaw)

            if let d = createdAt {
                if latestDate == nil || d > latestDate! {
                    latestDate = d
                }
            }
            if !model.isEmpty {
                modelCounts[model, default: 0] += 1
            }

            steps.append(TokenStepUsage(
                id: "\(conversationId)-\(stepIndex)-\(steps.count)",
                conversationId: conversationId,
                stepIndex: stepIndex,
                createdAt: createdAt,
                createdAtRaw: createdRaw,
                model: model,
                uncachedInput: uncached,
                cacheRead: cacheRead,
                output: output
            ))
        }

        let agg = aggregate(steps: steps)
        let primaryModel = modelCounts.max(by: { $0.value < $1.value })?.key ?? "unknown"
        let displayTitle = title.isEmpty ? "会话 \(String(conversationId.prefix(8)))" : title

        return ConversationUsageSummary(
            id: conversationId,
            title: displayTitle,
            lastUpdated: latestDate ?? fallbackDate,
            primaryModel: primaryModel,
            stepCount: agg.stepCount,
            uncachedInput: agg.uncachedInput,
            cacheRead: agg.cacheRead,
            output: agg.output,
            steps: steps
        )
    }

    nonisolated private static func intValue(_ any: Any?) -> Int {
        if let i = any as? Int { return i }
        if let n = any as? NSNumber { return n.intValue }
        return 0
    }

    nonisolated private static func parseISO8601(_ str: String) -> Date? {
        guard !str.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: str) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: str)
    }

    nonisolated static func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.2fM", Double(count) / 1_000_000.0)
        } else if count >= 10_000 {
            return String(format: "%.1fK", Double(count) / 1_000.0)
        } else {
            let nf = NumberFormatter()
            nf.numberStyle = .decimal
            return nf.string(from: NSNumber(value: count)) ?? "\(count)"
        }
    }

    nonisolated static func formatExactTokens(_ count: Int) -> String {
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        return nf.string(from: NSNumber(value: count)) ?? "\(count)"
    }

    nonisolated static func formatPercent(_ rate: Double) -> String {
        String(format: "%.1f%%", rate * 100.0)
    }
}
