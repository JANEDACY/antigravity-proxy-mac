import {
  App,
  applyDocumentTheme,
  applyHostStyleVariables,
} from "@modelcontextprotocol/ext-apps";

type TabName = "usage" | "proxy";
type RangeName = "current" | "today" | "7d" | "all";

interface UsageTotals {
  stepCount: number;
  uncachedInput: number;
  cacheRead: number;
  totalInput: number;
  cacheHitRate: number;
  output: number;
}

interface ModelUsage extends UsageTotals {
  model: string;
}

interface ConversationSummary extends UsageTotals {
  id: string;
  title: string;
  lastUpdated: string;
  primaryModel: string;
}

interface StepUsage {
  stepIndex: number;
  createdAt: string;
  model: string;
  uncachedInput: number;
  cacheRead: number;
  totalInput: number;
  cacheHitRate: number;
  output: number;
}

interface ProxyConfig {
  enabled: boolean;
  type: "socks5" | "http";
  host: string;
  port: number;
  username: string;
  password: string;
  fakeIpEnabled: boolean;
  timeoutMs: number;
  bypassDomains: string[];
}

interface SnapshotPayload {
  initialTab?: TabName;
  usage: {
    range: RangeName;
    error: string | null;
    scannedAt: string;
    activeConversation: ConversationSummary | null;
    selectedConversation: ConversationSummary | null;
    totals: UsageTotals;
    models: ModelUsage[];
    conversations: ConversationSummary[];
    steps: StepUsage[];
  };
  proxy: {
    config: ProxyConfig;
    logs: Array<{
      ts: string;
      pid: number;
      proc: string;
      proto: string;
      action: string;
      target: string;
      ms: number;
      ok: boolean;
      err?: string;
    }>;
    runtime: {
      sourceVersion: string;
      runtimeVersion: string;
      runtimeExists: boolean;
      originalRunning: boolean;
      proxiedRunning: boolean;
      launcherInstalled: boolean;
    };
  };
}

const app = new App({ name: "antigravity-proxy", version: "1.0.0" }, {});

let currentTab: TabName = "usage";
let currentRange: RangeName = "current";
let selectedConvId = "";
let autoRefresh = true;
let pollInFlight = false;
let lastSnapshot: SnapshotPayload | null = null;
let configDirty = false;

const el = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;

function esc(s: unknown): string {
  return String(s ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

function fmtCompact(n: number): string {
  if (n >= 1_000_000) return `${(n / 1_000_000).toFixed(2)}M`;
  if (n >= 10_000) return `${(n / 1_000).toFixed(1)}K`;
  return Number(n || 0).toLocaleString();
}

function fmtExact(n: number): string {
  return Number(n || 0).toLocaleString();
}

function fmtPct(rate: number): string {
  return `${(Number(rate || 0) * 100).toFixed(1)}%`;
}

function fmtTime(iso: string): string {
  if (!iso) return "-";
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return iso.slice(11, 19) || iso;
  return d.toLocaleTimeString([], { hour12: false });
}

function switchTab(tab: TabName) {
  currentTab = tab;
  el("tab-usage").classList.toggle("active", tab === "usage");
  el("tab-proxy").classList.toggle("active", tab === "proxy");
  el("panel-usage").classList.toggle("hidden", tab !== "usage");
  el("panel-proxy").classList.toggle("hidden", tab !== "proxy");
}

function renderSnapshot(data: SnapshotPayload) {
  lastSnapshot = data;
  const active = data.usage.activeConversation;

  // Always-visible live strip
  if (active) {
    el("strip-input").textContent = fmtCompact(active.totalInput);
    el("strip-cache").textContent = fmtCompact(active.cacheRead);
    el("strip-rate").textContent = fmtPct(active.cacheHitRate);
    el("strip-output").textContent = fmtCompact(active.output);
  } else {
    el("strip-input").textContent = "0";
    el("strip-cache").textContent = "0";
    el("strip-rate").textContent = "0.0%";
    el("strip-output").textContent = "0";
  }

  // Range KPIs
  const t = data.usage.totals;
  el("kpi-total-in").textContent = fmtCompact(t.totalInput);
  el("kpi-uncached").textContent = `新增未缓存: ${fmtExact(t.uncachedInput)}`;
  el("kpi-cache").textContent = fmtCompact(t.cacheRead);
  el("kpi-cache-exact").textContent = `精确值: ${fmtExact(t.cacheRead)}`;
  el("kpi-rate").textContent = fmtPct(t.cacheHitRate);
  el<HTMLDivElement>("kpi-rate-bar").style.width = `${Math.min(100, Math.max(0, t.cacheHitRate * 100)).toFixed(1)}%`;
  el("kpi-output").textContent = fmtCompact(t.output);
  el("kpi-steps").textContent = `共 ${t.stepCount} 次模型调用`;
  el("scan-time").textContent = `更新于 ${fmtTime(data.usage.scannedAt)}`;

  // Model table
  const modelTbody = el<HTMLTableSectionElement>("model-tbody");
  if (data.usage.models.length === 0) {
    modelTbody.innerHTML = `<tr><td colspan="6" class="muted">当前范围暂无模型调用记录</td></tr>`;
  } else {
    modelTbody.innerHTML = data.usage.models
      .map(
        (m) => `
      <tr>
        <td>${esc(m.model)}</td>
        <td class="num">${m.stepCount}</td>
        <td class="num">${fmtExact(m.uncachedInput)}</td>
        <td class="num ok">${fmtExact(m.cacheRead)}</td>
        <td class="num accent">${fmtPct(m.cacheHitRate)}</td>
        <td class="num purple">${fmtExact(m.output)}</td>
      </tr>`
      )
      .join("");
  }

  // Conversation dropdown
  const select = el<HTMLSelectElement>("conv-select");
  const prevChoice = selectedConvId || data.usage.selectedConversation?.id || "";
  if (data.usage.conversations.length === 0) {
    select.innerHTML = `<option value="">暂无会话日志</option>`;
    el("conv-meta").textContent = "";
    el("steps-tbody").innerHTML = `<tr><td colspan="7" class="muted">开始对话后这里会实时显示每一步 Token 明细</td></tr>`;
  } else {
    select.innerHTML = data.usage.conversations
      .map(
        (c) =>
          `<option value="${esc(c.id)}">${esc(c.title)} · 命中 ${fmtPct(c.cacheHitRate)} · 输出 ${fmtCompact(c.output)}</option>`
      )
      .join("");
    if (data.usage.conversations.some((c) => c.id === prevChoice)) {
      select.value = prevChoice;
    }
    const sel = data.usage.selectedConversation;
    el("conv-meta").textContent = sel
      ? `${sel.primaryModel} · ${sel.stepCount} 步`
      : "";

    el("steps-tbody").innerHTML = data.usage.steps
      .map(
        (s) => `
      <tr>
        <td>${esc(fmtTime(s.createdAt))}</td>
        <td>#${s.stepIndex}</td>
        <td>${esc(s.model)}</td>
        <td class="num">${fmtExact(s.uncachedInput)}</td>
        <td class="num ok">${fmtExact(s.cacheRead)}</td>
        <td class="num accent">${fmtPct(s.cacheHitRate)}</td>
        <td class="num purple">${fmtExact(s.output)}</td>
      </tr>`
      )
      .join("");
  }

  // Proxy & Runtime tab
  const rt = data.proxy.runtime;
  const modeBadge = rt.proxiedRunning
    ? `<span class="ok">● 当前正在代理版中运行</span>`
    : rt.originalRunning
      ? `<span class="warn">● 当前正在原版中运行（若要走免 TUN 代理，请退出原版并从 AntigravityProxy.app 启动）</span>`
      : `<span class="muted">● 未检测到桌面主进程</span>`;
  el("runtime-summary").innerHTML = `
    <div>${modeBadge}</div>
    <div style="margin-top:4px;" class="muted">原版版本: ${esc(rt.sourceVersion)} · Runtime 副本: ${esc(rt.runtimeVersion)}</div>
  `;

  if (!configDirty) {
    const c = data.proxy.config;
    el<HTMLInputElement>("cfg-enabled").checked = Boolean(c.enabled);
    el<HTMLInputElement>("cfg-fakeip").checked = Boolean(c.fakeIpEnabled);
    el<HTMLSelectElement>("cfg-type").value = c.type === "http" ? "http" : "socks5";
    el<HTMLInputElement>("cfg-host").value = c.host || "127.0.0.1";
    el<HTMLInputElement>("cfg-port").value = String(c.port || 12002);
    el<HTMLInputElement>("cfg-timeout").value = String(c.timeoutMs || 8000);
    el<HTMLInputElement>("cfg-user").value = c.username || "";
    el<HTMLInputElement>("cfg-pass").value = c.password || "";
    el<HTMLInputElement>("cfg-bypass").value = (c.bypassDomains || []).join(", ");
  }

  renderLogs(data.proxy.logs);
}

function renderLogs(logs: SnapshotPayload["proxy"]["logs"]) {
  const filter = el<HTMLInputElement>("log-filter").value.trim().toLowerCase();
  const errOnly = el<HTMLInputElement>("log-err-only").checked;
  const filtered = logs.filter((item) => {
    if (errOnly && item.ok) return false;
    if (!filter) return true;
    return (
      (item.target || "").toLowerCase().includes(filter) ||
      (item.proc || "").toLowerCase().includes(filter) ||
      (item.err || "").toLowerCase().includes(filter)
    );
  });

  const box = el("log-list");
  if (filtered.length === 0) {
    box.innerHTML = `<div class="muted">暂无匹配的代理连接日志</div>`;
    return;
  }
  box.innerHTML = filtered
    .slice(0, 80)
    .map(
      (item) => `
    <div class="log-row">
      <span style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;">
        <span class="${item.ok ? "ok" : "err"}">${item.ok ? "✓" : "✗"}</span>
        <span class="muted">${esc((item.ts || "").slice(11, 19))}</span>
        <span>[${esc(item.proto)}]</span>
        <span>${esc(item.target)}</span>
      </span>
      <span class="${item.ok ? "muted" : "err"}" style="flex-shrink:0;">
        ${item.ok ? `${item.ms}ms` : esc(item.err || "error")}
      </span>
    </div>`
    )
    .join("");
}

async function refreshSnapshot() {
  if (pollInFlight) return;
  pollInFlight = true;
  try {
    const res = await app.callServerTool({
      name: "get_snapshot",
      arguments: {
        range: currentRange,
        conversationId: selectedConvId,
      },
    });
    if (res?.structuredContent) {
      renderSnapshot(res.structuredContent as unknown as SnapshotPayload);
    }
  } catch {
    // View may be reloading or closing
  } finally {
    pollInFlight = false;
  }
}

async function scanPorts() {
  const btn = el<HTMLButtonElement>("btn-scan-ports");
  btn.disabled = true;
  try {
    const res = await app.callServerTool({
      name: "scan_ports",
      arguments: { host: el<HTMLInputElement>("cfg-host").value.trim() || "127.0.0.1" },
    });
    const ports = ((res?.structuredContent as { ports?: Array<{ port: number; label: string; suggestedType: "socks5" | "http"; reachable: boolean; latencyMs: number | null }> })?.ports || [])
      .filter((p) => p.reachable);
    const area = el("ports-area");
    if (ports.length === 0) {
      area.innerHTML = `<span class="muted" style="font-size:11px;">未探测到常见本地代理端口（请先启动 iKuuuVPN / Clash 等客户端并关闭 TUN）</span>`;
    } else {
      const curPort = Number(el<HTMLInputElement>("cfg-port").value);
      area.innerHTML = ports
        .map(
          (p) => `<button class="chip ${p.port === curPort ? "active" : ""}" data-port="${p.port}" data-type="${p.suggestedType}" type="button">:${p.port} ${esc(p.label)} (${p.latencyMs}ms)</button>`
        )
        .join("");
      area.querySelectorAll<HTMLButtonElement>(".chip").forEach((chip) => {
        chip.addEventListener("click", async () => {
          const port = Number(chip.dataset.port);
          const type = chip.dataset.type === "http" ? "http" : "socks5";
          el<HTMLInputElement>("cfg-port").value = String(port);
          el<HTMLSelectElement>("cfg-type").value = type;
          configDirty = false;
          await saveProxyConfig();
          await scanPorts();
        });
      });
    }
  } finally {
    btn.disabled = false;
  }
}

async function checkConnectivity() {
  const btn = el<HTMLButtonElement>("btn-check-conn");
  const area = el("conn-area");
  btn.disabled = true;
  area.innerHTML = `<div class="muted" style="font-size:11px;">正在通过当前代理检测出口 IP、Google OAuth 与 Gemini API...</div>`;
  try {
    const res = await app.callServerTool({
      name: "check_connectivity",
      arguments: {
        enabled: el<HTMLInputElement>("cfg-enabled").checked,
        type: el<HTMLSelectElement>("cfg-type").value === "http" ? "http" : "socks5",
        host: el<HTMLInputElement>("cfg-host").value.trim() || "127.0.0.1",
        port: Number(el<HTMLInputElement>("cfg-port").value) || 12002,
        username: el<HTMLInputElement>("cfg-user").value,
        password: el<HTMLInputElement>("cfg-pass").value,
      },
    });
    const data = res?.structuredContent as {
      egressIP?: string;
      location?: string;
      endpoints?: Array<{ name: string; ok: boolean; detail: string }>;
    };
    const eps = data?.endpoints || [];
    area.innerHTML = eps
      .map(
        (ep) => `
      <div class="endpoint-row">
        <span><span class="${ep.ok ? "ok" : "err"}">${ep.ok ? "✓" : "✗"}</span> ${esc(ep.name)}</span>
        <span class="muted">${esc(ep.detail)}</span>
      </div>`
      )
      .join("");
  } catch (err) {
    area.innerHTML = `<div class="err" style="font-size:11px;">检测失败: ${esc(err)}</div>`;
  } finally {
    btn.disabled = false;
  }
}

async function saveProxyConfig() {
  const msgEl = el("cfg-msg");
  const res = await app.callServerTool({
    name: "save_proxy_config",
    arguments: {
      enabled: el<HTMLInputElement>("cfg-enabled").checked,
      fakeIpEnabled: el<HTMLInputElement>("cfg-fakeip").checked,
      type: el<HTMLSelectElement>("cfg-type").value === "http" ? "http" : "socks5",
      host: el<HTMLInputElement>("cfg-host").value.trim() || "127.0.0.1",
      port: Number(el<HTMLInputElement>("cfg-port").value) || 12002,
      timeoutMs: Number(el<HTMLInputElement>("cfg-timeout").value) || 8000,
      username: el<HTMLInputElement>("cfg-user").value,
      password: el<HTMLInputElement>("cfg-pass").value,
      bypassDomains: el<HTMLInputElement>("cfg-bypass").value,
    },
  });
  configDirty = false;
  if (res?.structuredContent) {
    msgEl.textContent = "已保存并将在 1 秒内对代理版 Antigravity 热生效";
    await refreshSnapshot();
  }
}

function bindEvents() {
  el("tab-usage").addEventListener("click", () => switchTab("usage"));
  el("tab-proxy").addEventListener("click", () => {
    switchTab("proxy");
    scanPorts();
  });

  el("btn-refresh").addEventListener("click", () => refreshSnapshot());
  el("btn-auto").addEventListener("click", () => {
    autoRefresh = !autoRefresh;
    el("btn-auto").textContent = autoRefresh ? "实时 2.5s" : "已暂停";
    el("live-dot").classList.toggle("paused", !autoRefresh);
  });

  el("range-pills").querySelectorAll<HTMLButtonElement>(".pill").forEach((btn) => {
    btn.addEventListener("click", () => {
      currentRange = (btn.dataset.range as RangeName) || "current";
      el("range-pills")
        .querySelectorAll(".pill")
        .forEach((p) => p.classList.toggle("active", p === btn));
      refreshSnapshot();
    });
  });

  el<HTMLSelectElement>("conv-select").addEventListener("change", (e) => {
    selectedConvId = (e.target as HTMLSelectElement).value;
    refreshSnapshot();
  });

  ["cfg-enabled", "cfg-fakeip", "cfg-type", "cfg-host", "cfg-port", "cfg-timeout", "cfg-user", "cfg-pass", "cfg-bypass"].forEach(
    (id) => {
      el(id).addEventListener("input", () => {
        configDirty = true;
      });
      el(id).addEventListener("change", () => {
        configDirty = true;
      });
    }
  );

  el("btn-save-cfg").addEventListener("click", () => saveProxyConfig());
  el("btn-scan-ports").addEventListener("click", () => scanPorts());
  el("btn-check-conn").addEventListener("click", () => checkConnectivity());

  el("log-filter").addEventListener("input", () => {
    if (lastSnapshot) renderLogs(lastSnapshot.proxy.logs);
  });
  el("log-err-only").addEventListener("change", () => {
    if (lastSnapshot) renderLogs(lastSnapshot.proxy.logs);
  });
  el("btn-clear-logs").addEventListener("click", async () => {
    await app.callServerTool({ name: "clear_proxy_logs", arguments: {} });
    await refreshSnapshot();
  });

  el("btn-sync-runtime").addEventListener("click", async () => {
    const btn = el<HTMLButtonElement>("btn-sync-runtime");
    const out = el("sync-output");
    btn.disabled = true;
    out.classList.remove("hidden");
    out.textContent = "正在同步并重签 Runtime 副本，请稍候...";
    try {
      const res = await app.callServerTool({ name: "sync_runtime", arguments: {} });
      const sc = res?.structuredContent as { ok?: boolean; output?: string };
      out.textContent = sc?.output || (sc?.ok ? "同步完成" : "同步失败");
      await refreshSnapshot();
    } finally {
      btn.disabled = false;
    }
  });
}

// Register handlers BEFORE connect()
app.ontoolinput = ({ arguments: args }) => {
  const a = args as { tab?: TabName; range?: RangeName } | undefined;
  if (a?.tab === "proxy" || a?.tab === "usage") switchTab(a.tab);
  if (a?.range) {
    currentRange = a.range;
    el("range-pills")
      .querySelectorAll(".pill")
      .forEach((p) => p.classList.toggle("active", (p as HTMLElement).dataset.range === currentRange));
  }
};

app.ontoolresult = (result) => {
  const sc = result?.structuredContent as unknown as SnapshotPayload | undefined;
  if (sc?.usage && sc?.proxy) {
    if (sc.initialTab === "proxy" || sc.initialTab === "usage") {
      switchTab(sc.initialTab);
    }
    renderSnapshot(sc);
  }
};

app.onhostcontextchanged = (ctx) => {
  if (ctx.theme) applyDocumentTheme(ctx.theme);
  if (ctx.styles?.variables) applyHostStyleVariables(ctx.styles.variables);
};

async function init() {
  bindEvents();
  await app.connect();
  const ctx = app.getHostContext();
  if (ctx?.theme) applyDocumentTheme(ctx.theme);
  if (ctx?.styles?.variables) applyHostStyleVariables(ctx.styles.variables);

  // Initial snapshot & 2.5s auto-refresh loop
  await refreshSnapshot();
  setInterval(() => {
    if (autoRefresh) {
      refreshSnapshot();
    }
  }, 2500);
}

void init();
