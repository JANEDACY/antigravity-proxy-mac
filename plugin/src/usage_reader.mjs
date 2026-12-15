import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const BRAIN_DIR = path.join(os.homedir(), ".gemini", "antigravity", "brain");
const MAX_STEPS_RETURNED = 150;

export class UsageReader {
  constructor(brainDir = BRAIN_DIR) {
    this.brainDir = brainDir;
    this.cache = new Map();
  }

  async getSnapshot({ range = "current", conversationId = "" } = {}) {
    const { conversations, error } = await this.scanAll();
    const active = conversations[0] || null;
    const selected =
      (conversationId && conversations.find((c) => c.id === conversationId)) ||
      active ||
      null;

    const filteredSteps = this.filterSteps(conversations, range, selected);
    const totals = this.aggregateSteps(filteredSteps);
    const models = this.aggregateByModel(filteredSteps);

    return {
      range,
      error,
      scannedAt: new Date().toISOString(),
      conversationCount: conversations.length,
      activeConversation: active ? this.compactConversation(active) : null,
      selectedConversation: selected ? this.compactConversation(selected) : null,
      totals,
      models,
      conversations: conversations.slice(0, 40).map((c) => this.compactConversation(c)),
      steps: selected
        ? selected.steps.slice(-MAX_STEPS_RETURNED).reverse()
        : [],
    };
  }

  compactConversation(conv) {
    return {
      id: conv.id,
      title: conv.title,
      lastUpdated: conv.lastUpdated,
      primaryModel: conv.primaryModel,
      stepCount: conv.stepCount,
      uncachedInput: conv.uncachedInput,
      cacheRead: conv.cacheRead,
      totalInput: conv.totalInput,
      cacheHitRate: conv.cacheHitRate,
      output: conv.output,
    };
  }

  filterSteps(conversations, range, selected) {
    if (range === "current") {
      return selected ? selected.steps : [];
    }
    const now = new Date();
    let cutoffMs = 0;
    if (range === "today") {
      const start = new Date(now.getFullYear(), now.getMonth(), now.getDate());
      cutoffMs = start.getTime();
    } else if (range === "7d") {
      cutoffMs = now.getTime() - 7 * 24 * 60 * 60 * 1000;
    }

    const out = [];
    for (const conv of conversations) {
      for (const s of conv.steps) {
        if (cutoffMs === 0 || (s.createdAtMs && s.createdAtMs >= cutoffMs)) {
          out.push(s);
        }
      }
    }
    return out;
  }

  aggregateSteps(steps) {
    let uncachedInput = 0;
    let cacheRead = 0;
    let output = 0;
    for (const s of steps) {
      uncachedInput += s.uncachedInput;
      cacheRead += s.cacheRead;
      output += s.output;
    }
    const totalInput = uncachedInput + cacheRead;
    const cacheHitRate = totalInput > 0 ? cacheRead / totalInput : 0;
    return {
      stepCount: steps.length,
      uncachedInput,
      cacheRead,
      totalInput,
      cacheHitRate,
      output,
    };
  }

  aggregateByModel(steps) {
    const map = new Map();
    for (const s of steps) {
      const key = s.model || "unknown";
      const cur = map.get(key) || {
        model: key,
        stepCount: 0,
        uncachedInput: 0,
        cacheRead: 0,
        output: 0,
      };
      cur.stepCount += 1;
      cur.uncachedInput += s.uncachedInput;
      cur.cacheRead += s.cacheRead;
      cur.output += s.output;
      map.set(key, cur);
    }
    return Array.from(map.values())
      .map((m) => {
        const totalInput = m.uncachedInput + m.cacheRead;
        return {
          ...m,
          totalInput,
          cacheHitRate: totalInput > 0 ? m.cacheRead / totalInput : 0,
        };
      })
      .sort((a, b) => b.totalInput - a.totalInput);
  }

  async scanAll() {
    let entries;
    try {
      entries = await fs.readdir(this.brainDir, { withFileTypes: true });
    } catch (err) {
      return {
        conversations: [],
        error: `无法读取日志目录 ${this.brainDir}: ${err.message}`,
      };
    }

    const nextCache = new Map();
    const conversations = [];

    for (const entry of entries) {
      if (!entry.isDirectory() || entry.name.startsWith(".")) continue;
      const convId = entry.name;
      const transcriptPath = path.join(
        this.brainDir,
        convId,
        ".system_generated",
        "logs",
        "transcript.jsonl"
      );

      let st;
      try {
        st = await fs.stat(transcriptPath);
      } catch {
        continue;
      }

      const cached = this.cache.get(transcriptPath);
      if (cached && cached.size === st.size && Math.abs(cached.mtimeMs - st.mtimeMs) < 1) {
        nextCache.set(transcriptPath, cached);
        if (cached.summary.stepCount > 0) {
          conversations.push(cached.summary);
        }
        continue;
      }

      const summary = await this.parseTranscriptFile(transcriptPath, convId, st.mtimeMs);
      if (summary) {
        nextCache.set(transcriptPath, {
          size: st.size,
          mtimeMs: st.mtimeMs,
          summary,
        });
        if (summary.stepCount > 0) {
          conversations.push(summary);
        }
      }
    }

    this.cache = nextCache;
    conversations.sort((a, b) => b.lastUpdatedMs - a.lastUpdatedMs);
    return { conversations, error: null };
  }

  async parseTranscriptFile(filePath, convId, fallbackMtimeMs) {
    let raw;
    try {
      raw = await fs.readFile(filePath, "utf8");
    } catch {
      return null;
    }

    let title = "";
    const steps = [];
    let latestMs = 0;
    const modelCounts = new Map();

    for (const line of raw.split("\n")) {
      const trimmed = line.trim();
      if (!trimmed) continue;
      let obj;
      try {
        obj = JSON.parse(trimmed);
      } catch {
        continue;
      }

      if (!title && obj.source === "USER_EXPLICIT" && obj.type === "USER_INPUT" && typeof obj.content === "string") {
        const firstLine = obj.content
          .split("\n")
          .map((s) => s.trim())
          .find((s) => s.length > 0 && !(s.startsWith("<") && s.endsWith(">")));
        if (firstLine) {
          title = firstLine.length > 48 ? `${firstLine.slice(0, 48)}…` : firstLine;
        }
      }

      const hasUsage =
        obj.input_tokens !== undefined ||
        obj.cache_read_tokens !== undefined ||
        obj.output_tokens !== undefined;
      if (!hasUsage) continue;

      const uncachedInput = Number(obj.input_tokens || 0);
      const cacheRead = Number(obj.cache_read_tokens || 0);
      const output = Number(obj.output_tokens || 0);
      const totalInput = uncachedInput + cacheRead;
      const cacheHitRate = totalInput > 0 ? cacheRead / totalInput : 0;
      const stepIndex = Number(obj.step_index || 0);
      const model = typeof obj.model === "string" ? obj.model : "";
      const createdAtRaw = typeof obj.created_at === "string" ? obj.created_at : "";
      const parsedMs = createdAtRaw ? Date.parse(createdAtRaw) : NaN;
      const createdAtMs = Number.isFinite(parsedMs) ? parsedMs : null;

      if (createdAtMs && createdAtMs > latestMs) {
        latestMs = createdAtMs;
      }
      if (model) {
        modelCounts.set(model, (modelCounts.get(model) || 0) + 1);
      }

      steps.push({
        stepIndex,
        createdAt: createdAtRaw,
        createdAtMs,
        model,
        uncachedInput,
        cacheRead,
        totalInput,
        cacheHitRate,
        output,
      });
    }

    const agg = this.aggregateSteps(steps);
    let primaryModel = "unknown";
    let bestCount = -1;
    for (const [m, cnt] of modelCounts.entries()) {
      if (cnt > bestCount) {
        bestCount = cnt;
        primaryModel = m;
      }
    }

    const lastUpdatedMs = latestMs || fallbackMtimeMs || Date.now();
    return {
      id: convId,
      title: title || `会话 ${convId.slice(0, 8)}`,
      lastUpdated: new Date(lastUpdatedMs).toISOString(),
      lastUpdatedMs,
      primaryModel,
      ...agg,
      steps,
    };
  }
}
